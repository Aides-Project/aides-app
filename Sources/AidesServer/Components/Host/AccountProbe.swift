import AidesCore
import Foundation
import Vapor

extension OperationGateway {
    /// An explicit account-management request, never a component operation.
    /// This works before any Area binding exists. No target, credentials or
    /// protocol parameters are accepted from the party requesting the check.
    func probeAccount(_ p: CJ, device: UUID, service: AidesService,
                      transport: ServiceTransport = .init()) async throws -> CJ {
        try p.fields("action connection revision workspaceID hostCapabilities", "probeAccount")
        let id = try p.identifier("connection")
        let state = await service.store.snapshot()
        let actor = try policy.page(device, in:state)
        guard p["action"] == .string("probeAccount"), p["workspaceID"]?.uuid == actor.workspace,
              let revision = p["revision"]?.intValue, revision == state.contextRevision,
              registry.workspace == service.host.directory else { throw Abort(.conflict) }
        guard let row = state.components.connections[id], row["id"]?.uuid == id,
              let installation = row["installation"]?.uuid,
              let package = state.installed?[installation.uuidString], package.installation == installation,
              let generation = package.generation else { throw Abort(.notFound) }
        let lease = try state.connectionLease(id)
        try package.requireClient(p)
        try registry.verifyContents(package)

        if row["method"] == .string("oauth"), row["origin"] == .string(GitHubAppOAuth.origin) {
            let account = try HostAccount.decode(row)
            try GitHubAppOAuth.validate(account,package:package)
            let check: @Sendable () async throws -> Void = {
                let current = await service.store.snapshot()
                try account.validateOwner(in:current)
                try account.validateAuthorization(in:current)
                guard try policy.page(device,in:current) == actor,
                      try current.connectionLease(id) == lease, current.components.connections[id] == row,
                      current.installed?[installation.uuidString]?.generation == generation
                else { throw Abort(.conflict) }
            }
            let coordinator = OAuthCoordinator.current
            let credential: HostAccountSecret
            do {
                credential = try await coordinator.credential(account,host:service.host,store:service.store,check:check)
            } catch { return AccountProbe.Result.unavailable.payload }
            let validate: @Sendable () async throws -> Void = {
                try await check()
                guard !credential.expired, try HostAccountVault(host:service.host).read(account).version == credential.version
                else { throw Abort(.conflict) }
            }
            let result: AccountProbe.Result
            do {
                let user = try await GitHubAppAPI(access:credential.access,transport:coordinator.transport,
                                                  check:validate).user()
                result = user.subject == account.subject ? .verified : .rejected
            } catch ComponentAdapterError.denied { result = .rejected }
            catch { result = .failed }
            try await validate()
            return result.payload
        }

        let probe: AccountProbe
        let secret: String
        let owner: UUID
        let vault = HostAccountVault(host:service.host)
        do {
            owner = try HostAccount.custodian(in:state)
            probe = try AccountProbe(row:row, package:package)
            secret = try probe.credential(id, row:row, state:state, vault:vault)
        } catch {
            return AccountProbe.Result.unavailable.payload
        }

        // DNS, TLS and provider processing may outlive the initiating device
        // or credential generation. Unrelated edits do not invalidate a probe.
        let check: @Sendable () async throws -> Void = {
            let current = await service.store.snapshot()
            guard try policy.page(device, in:current) == actor,
                  try HostAccount.custodian(in:current) == owner,
                  try current.connectionLease(id) == lease, current.components.connections[id] == row,
                  current.installed?[installation.uuidString]?.generation == generation,
                  try probe.credential(id, row:row, state:current, vault:vault) == secret
            else { throw Abort(.conflict) }
        }
        try await check()
        let result: AccountProbe.Result
        do { result = try await probe.run(secret, transport:transport, check:check) }
        catch ComponentAdapterError.denied { result = .rejected }
        catch IMAPError.rejected { result = .rejected }
        catch { result = .failed }
        try await check()
        return result.payload
    }
}

private struct AccountProbe: Sendable {
    enum Result: String {
        case verified, rejected, failed, unavailable
        var payload: CJ { .object(["status":.string(rawValue)]) }
    }

    private enum Target: Sendable {
        case github, cloudflare, notion, webdav, incoming, outgoing, service(ServiceIdentityProbe)
    }

    private let target: Target
    private let endpoint: ServiceEndpoint
    private let account: HostAccount?
    private let definition: CJ
    private let operation: CJ

    init(row: CJ, package: InstalledComponent) throws {
        let denied = ComponentAdapterError.denied
        guard let entry = row["entry"]?.stringValue,
              let connector = package.manifest.connectors?.first(where:{ $0.id == entry }),
              let body = package.definitions?[connector.entry],
              let operations = body["operations"]?.list else { throw denied }
        definition = body
        if row["generation"] == nil {
            let origin = "https://api.github.com"
            guard row["origin"] == .string(origin),
                  let op = operations.first(where:{
                      $0["execution"]?["adapter"] == .string("http") &&
                      $0["execution"]?["method"] == .string("GET") &&
                      $0["execution"]?["url"]?.text.hasPrefix(origin + "/repos/") == true &&
                      $0["connection"]?.stringValue != nil
                  }) else { throw denied }
            account = nil
            operation = op
            target = .github
            endpoint = try ServiceEndpoint(official:origin)
            return
        }
        let principal = try HostAccount.decode(row)
        let service = try ComponentServiceSource.source(principal.declaration).map {
            try ServiceSourceGrant(source:$0,component:package.manifest.id,definition:body)
        }
        guard principal.method != "oauth", !principal.expired,
              !ComponentOAuthService.required(entry:entry, declaration:principal.declaration,
                                               origin:principal.origin, endpoint:principal.endpoint),
              let op = operations.first(where:{
                  $0["connection"] == .string(principal.declaration) &&
                  $0["execution"]?["adapter"] == .string("host") &&
                  $0["execution"]?["capability"] == .string("service") &&
                  $0["execution"]?["profile"]?["id"] == .string(principal.declaration) &&
                  (service == nil || ($0["execution"]?["action"] == .string("read") &&
                      (try? service?.validate(principal,operation:$0)) != nil))
              }) else { throw denied }
        account = principal
        operation = op
        switch principal.declaration {
        case "cloudflare":
            guard principal.method == "token", principal.origin == CloudflareService.origin,
                  principal.endpoint == nil, !principal.privateNetwork, CloudflareService.validID(principal.subject),
                  principal.scopes.isSubset(of:CloudflareService.permissions),
                  !principal.scopes.isDisjoint(with:["account.read","zone.read"]) else { throw denied }
            target = .cloudflare
            endpoint = try ServiceEndpoint(official:CloudflareService.base)
        case "notion":
            try NotionService.validateAccount(principal)
            target = .notion
            endpoint = try ServiceEndpoint(official:NotionService.origin + "/v1")
        case "webdav":
            target = .webdav
            endpoint = try WebDAVService.endpoint(principal)
        case "imap","icloud":
            guard (IMAPService.routes + MailComposeService.routes).contains(where:{
                $0.profile == entry && $0.scopes.isSubset(of:principal.scopes)
            }) else { throw denied }
            target = .incoming
            endpoint = try IMAPClient.endpoint(principal)
        case "smtp","icloudsmtp":
            target = .outgoing
            endpoint = try SMTPClient.endpoint(principal)
        default: throw denied
        }
    }

    func credential(_ id: UUID, row: CJ, state: ServerState, vault: HostAccountVault) throws -> String {
        try state.checkConnection(row,id:id,operation:operation,definition:definition)
        guard let account else { return try vault.httpKey(for:id,in:state) }
        let saved = try vault.read(account)
        guard !account.expired, !saved.expired, saved.oauth == nil, saved.refresh == nil else {
            throw ComponentAdapterError.denied
        }
        return saved.access
    }

    func run(_ secret: String, transport: ServiceTransport,
             check: @escaping @Sendable () async throws -> Void) async throws -> Result {
        let path: [String]
        var headers = ["Authorization":"Bearer " + secret]
        switch target {
        case .service(let plan):
            var url = try plan.url()
            var fields = ["Accept":"application/json"]
            try ServiceCredentials.apply(secret,account:plan.account,endpoint:endpoint,url:&url,headers:&fields)
            let response = try await transport.send(endpoint,url:url,method:"GET",headers:fields,
                                                     limit:65536,timeout:15,beforeWrite:check)
            if [401,403].contains(response.status) { return .rejected }
            guard response.status == 200, OAuthStandardService.isJSON(response) else { return .failed }
            let identity = try ComponentJSONDocument.decode(response.body,path:"accountProbe",maxDepth:16)
            return try plan.matches(identity) ? .verified : .rejected
        case .incoming, .outgoing:
            guard let account else { return .unavailable }
            try await transport.mail(endpoint,timeout:15) { stream in
                try await check()
                if case .incoming = target {
                    try await IMAPWire.probe(stream,user:account.subject,password:secret,check:check)
                } else {
                    try await SMTPClient.probe(stream,user:account.subject,password:secret,
                                               greeting:endpoint.scheme == "smtps",check:check)
                }
            }
            return .verified
        case .webdav:
            guard let account else { return .unavailable }
            // OPTIONS is often anonymous. Only ask for the bound root itself.
            let plan = try ServiceCommand.propfind(depth:0).prepare(on:endpoint,path:[],action:"read",headers:[:])
            headers = plan.headers
            headers["Authorization"] = "Basic " + Data((account.subject + ":" + secret).utf8).base64EncodedString()
            let root = try endpoint.url()
            let response = try await transport.send(endpoint,url:root,method:plan.method,headers:headers,
                                                     body:plan.body,limit:65536,timeout:15,beforeWrite:check)
            if [401,403].contains(response.status) { return .rejected }
            let items = try response.multistatus(on:endpoint)
            guard items.count == 1, let item = items.first, item.url.path == root.path,
                  item.status == nil || item.status == 200,
                  item.properties["resourcetype"] == "collection" else { return .failed }
            return .verified
        case .github: path = ["user"]
        case .notion:
            path = ["users","me"]
            headers["Notion-Version"] = NotionService.version
        case .cloudflare:
            guard let account else { return .unavailable }
            // Reuse the existing scoped account identity read when granted.
            // A zone-only token must not be used to read account information.
            path = account.scopes.contains("account.read")
                ? ["accounts",account.subject] : ["user","tokens","verify"]
        }
        if case .github = target { headers["Accept"] = "application/vnd.github+json" }
        else { headers["Accept"] = "application/json" }
        let response = try await transport.send(endpoint,url:endpoint.url(segments:path),method:"GET",
                                                 headers:headers,limit:65536,timeout:15,beforeWrite:check)
        if [401,403].contains(response.status) { return .rejected }
        guard response.status == 200 else { return .failed }
        let identity = try ComponentJSONDocument.decode(response.body,path:"accountProbe")
        switch target {
        case .github:
            guard let id = identity["id"]?.intValue, id > 0,
                  let login = identity["login"]?.stringValue, !login.isEmpty else { return .failed }
        case .cloudflare:
            guard let account, identity["success"] == .bool(true), identity["errors"]?.list.isEmpty != false,
                  let id = identity["result"]?["id"]?.stringValue, CloudflareService.validID(id) else { return .failed }
            if account.scopes.contains("account.read") {
                guard id == account.subject else { return .rejected }
            } else {
                guard identity["result"]?["status"] == .string("active") else { return .rejected }
            }
        case .notion:
            guard let account, NotionService.internalBot(identity, workspace:account.subject) else { return .rejected }
        default: return .failed
        }
        return .verified
    }
}

/// An explicit user-initiated check, never a source of workspace identity
/// proofs. In particular a successful check must not group manual accounts.
struct ServiceIdentityProbe: Sendable {
    let account: HostAccount
    let endpoint: ServiceEndpoint

    init(_ account: HostAccount) throws {
        guard let source = ComponentServiceSource.source(account.entry), account.declaration == source.id,
              source.method == account.method, account.origin == source.origin, !account.expired,
              source.validSubject(account.subject) else { throw ComponentAdapterError.denied }
        self.account = account
        switch account.entry {
        case "wordpress": endpoint = try ServiceEndpoint.selfHosted(account)
        case "zotero","toggl":
            guard account.endpoint == nil, !account.privateNetwork else { throw ComponentAdapterError.denied }
            endpoint = try ServiceEndpoint(official:source.origin)
        default: throw ComponentAdapterError.denied
        }
    }

    func url() throws -> URL {
        switch account.entry {
        case "wordpress":
            return try endpoint.url(segments:["wp-json","wp","v2","users","me"],query:[
                .init(name:"context",value:"edit"),.init(name:"_fields",value:"id,username")
            ])
        case "zotero": return try endpoint.url(segments:["keys","current"])
        case "toggl": return try endpoint.url(segments:["api","v9","me"])
        default: throw ComponentAdapterError.denied
        }
    }

    func matches(_ identity: CJ) throws -> Bool {
        let field = account.entry == "zotero" ? "userID" : "id"
        guard identity["error"] == nil, let id = identity[field]?.intValue,
              (1...9_007_199_254_740_991).contains(id) else { throw ComponentAdapterError.invalid }
        if account.entry == "wordpress" {
            guard let user = identity["username"]?.stringValue else { throw ComponentAdapterError.invalid }
            return user.utf8.elementsEqual(account.subject.utf8)
        }
        return String(id) == account.subject
    }
}
