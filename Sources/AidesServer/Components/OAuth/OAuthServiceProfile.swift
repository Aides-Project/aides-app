import AidesCore
import Foundation

/// Parses the signed payload, never an authorization grant. Delivery owns signature,
/// freshness and rollback checks. The installer owns the component's provenance.
struct OAuthServiceSnapshot: Equatable, Sendable {
    static let maximumBytes = 1 << 20
    let kind = "aides.oauth"
    let schemaVersion: Int
    let revision: Int
    let issuedAt: Date
    let expiresAt: Date
    let profiles: [OAuthServiceProfile]

    init(payload: Data) throws {
        guard payload.count <= Self.maximumBytes, !payload.starts(with: [0xef, 0xbb, 0xbf]),
              String(validating: payload, as: UTF8.self) != nil,
              let root = try? PackageJSON.decode(payload, path: "oauth", maxDepth: 16, unsignedIntegersOnly: true),
              root.objectValue?.count == 6, root["kind"] == .string(kind),
              let version = root["schemaVersion"]?.intValue, [1,2].contains(version),
              let list = root["profiles"]?.arrayValue, list.count <= 256 else { throw invalidProfile }
        schemaVersion = version
        revision = try positive(root["revision"])
        let clock = ISO8601DateFormatter()
        func date(_ key: String) throws -> Date {
            guard let text = root[key]?.stringValue, text.utf8.count == 20, text >= "2000",
                  let date = clock.date(from: text), clock.string(from: date) == text else { throw invalidProfile }
            return date
        }
        issuedAt = try date("issuedAt")
        expiresAt = try date("expiresAt")
        guard issuedAt < expiresAt, expiresAt.timeIntervalSince(issuedAt) <= 14 * 86_400 else { throw invalidProfile }

        var last = ""
        var repositories = [String: Int]()
        var components = [Int: String]()
        profiles = try list.map { row in
            let service = try OAuthServiceProfile(row)
            guard last < service.id, repositories[service.component, default: service.repositoryID] == service.repositoryID,
                  components[service.repositoryID, default: service.component] == service.component else { throw invalidProfile }
            repositories[service.component] = service.repositoryID
            components[service.repositoryID] = service.component
            last = service.id
            return service
        }
        guard profiles.contains(where:{ !$0.actions.isEmpty }) == (version == 2) else { throw invalidProfile }
    }

    func checkTime(_ now: Date = .now) throws {
        guard now < expiresAt, issuedAt.timeIntervalSince(now) <= 300 else {
            throw StorageError("The OAuth configuration expired or the system clock is incorrect.")
        }
    }
}

private let invalidProfile = StorageError("Invalid OAuth service configuration.")

private func positive(_ value: CJ?) throws -> Int {
    guard let n = value?.intValue, (1...9_007_199_254_740_991).contains(n) else { throw invalidProfile }
    return n
}

/// Signed public clients use one identity lookup and a closed operation table. Explicit
/// adapters keep ownership of their names and destinations, including while disabled.
struct OAuthServiceProfile: Equatable, Sendable {
    struct Read: Equatable, Sendable {
        let operation, method, path, scope: String
        let fields, callers: [String]
    }

    let id, status, name: String
    let nameZh: String?
    let revision, minimumCapability, repositoryID, ownerID: Int
    let component, repository, entry, declaration, origin: String
    let clientType, clientID, issuer, authorizationURL, tokenURL: String
    let revocationURL: String?
    let callbackType, callbackPath, identityPath, identityField, apiRoot: String
    let scopes: [String: String]
    enum RefreshPolicy: String, Sendable { case rotate, retainIfOmitted }
    let refreshPolicy: RefreshPolicy
    let native: Bool
    let actions: [OAuthServiceAction]
    // Empty for v2. Never synthesize a legacy GET from a table entry.
    let read: Read
    let semanticDigest: String

    var isActive: Bool { status == "active" && minimumCapability == (actions.isEmpty ? 1 : 2) }
    var scopeSeparator: String { native && id == "linear" ? "," : " " }
    var profileID: String { native ? id : (actions.isEmpty ? "oauth." : "oauth.v2.") + id }

    init(_ object: CJ) throws {
        let table = object["actions"] != nil
        native = object["native"] == .bool(true)
        let count = 25 + (object["nameZh"] == nil ? 0 : 1) + (table ? 1 : 0) + (native ? 1 : 0)
        guard !native || table, var semantic = object.objectValue, semantic.count == count,
              semantic.keys.allSatisfy({ $0.utf8.allSatisfy { $0 < 128 } }) else { throw invalidProfile }
        func text(_ key: String) throws -> String {
            guard let value = object[key]?.stringValue, value.utf8.allSatisfy({ $0 < 128 }) else { throw invalidProfile }
            return value
        }
        func label(_ key: String) throws -> String {
            guard let value = object[key]?.stringValue, (1...160).contains(value.utf8.count),
                  value.unicodeScalars.first?.properties.isWhitespace == false,
                  value.unicodeScalars.last?.properties.isWhitespace == false,
                  !value.unicodeScalars.contains(where: {
                      [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
                  }) else { throw invalidProfile }
            return value
        }
        id = try text("id")
        revision = try positive(object["revision"])
        status = try text("status")
        name = try label("name")
        nameZh = try object["nameZh"].map { _ in try label("nameZh") }
        minimumCapability = try positive(object["minimumCapability"])
        component = try text("component")
        repository = try text("repository")
        repositoryID = try positive(object["repositoryID"])
        ownerID = try positive(object["ownerID"])
        entry = try text("entry")
        declaration = try text("declaration")
        guard Self.validID(id), entry == id, declaration == id,
              ["active", "disabled", "withdrawn"].contains(status),
              PackageContract.validID(component), repository == "Aides-Project/comp-" + component,
              ownerID == OfficialCatalog.ownerID else { throw invalidProfile }

        origin = try text("origin")
        issuer = try text("issuer")
        clientType = try text("clientType")
        clientID = try text("clientID")
        callbackType = try text("callbackType")
        callbackPath = try text("callbackPath")
        authorizationURL = try text("authorizationURL")
        tokenURL = try text("tokenURL")
        // Airtable has no programmatic withdrawal endpoint. Pin an explicit
        // absence in the signed document, never a human-facing account URL.
        if table, native, id == "airtable" {
            guard object["revocationURL"] == .null else { throw invalidProfile }
            revocationURL = nil
        } else {
            revocationURL = try text("revocationURL")
        }
        guard Self.validOrigin(origin), Self.validOrigin(issuer), clientType == "public",
              clientID.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._~-]{0,255}/) != nil,
              callbackType == (native && id == "trakt" ? "appLink" : "loopback"),
              callbackPath == "/oauth/" + id else { throw invalidProfile }
        let endpoints = [authorizationURL, tokenURL] + (revocationURL.map { [$0] } ?? [])
        for (index, endpoint) in endpoints.enumerated() {
            let base = table && index > 0 && endpoint.hasPrefix(origin + "/") ? origin : issuer
            guard endpoint.hasPrefix(base + "/"), Self.validPath(String(endpoint.dropFirst(base.count)))
            else { throw invalidProfile }
        }

        identityPath = try text("identityPath")
        identityField = try text("identityField")
        apiRoot = try text("apiRoot")
        guard Self.validPath(apiRoot), Self.validField(identityField), Self.validPath(identityPath),
              identityPath.hasPrefix(apiRoot + "/") ||
                  (native && id == "linear" && apiRoot == "/graphql" && identityPath == apiRoot),
              Set(endpoints + [origin + identityPath]).count == endpoints.count + 1
        else { throw invalidProfile }
        if table {
            guard minimumCapability == 2, id.count <= 55, !native || Self.requiresNative(id),
                  ComponentServiceSource.source(id) == nil, !ComponentServiceSource.reserves(origin),
                  !ComponentServiceSource.reserves(issuer),
                  let policy = RefreshPolicy(rawValue:try text("refreshPolicy")),
                  let local = object["scopes"]?.objectValue, (1...32).contains(local.count),
                  local.allSatisfy({ key, value in
                      key.wholeMatch(of:/[a-z][a-z0-9._-]{0,63}/) != nil &&
                      value.stringValue?.wholeMatch(of:#/[A-Za-z0-9][A-Za-z0-9._:/-]{0,255}/#) != nil
                  }), let list = object["actions"]?.arrayValue, (1...32).contains(list.count)
            else { throw invalidProfile }
            refreshPolicy = policy
            scopes = local.compactMapValues(\.stringValue)
            let root = apiRoot, driver = native
            actions = try list.map { try OAuthServiceAction($0,root:root,native:driver) }
            guard Set(scopes.values).count == scopes.count,
                  Set(actions.map(\.operation)).count == actions.count,
                  Set(actions.flatMap(\.scopes)) == Set(scopes.keys) else { throw invalidProfile }
            for route in actions.compactMap(\.http) {
                guard route.path != identityPath, !endpoints.contains(origin + route.path)
                else { throw invalidProfile }
            }
            read = Read(operation:"",method:"",path:"",scope:"",fields:[],callers:[])
        } else {
            actions = []
            refreshPolicy = .rotate
            guard object["scopes"]?.objectValue?.count == 1, let permission = object["scopes"]?["read"]?.stringValue,
                  permission.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._:/-]{0,255}/#) != nil,
                  let query = object["read"], query.objectValue?.count == 6,
                  let operation = query["operation"]?.stringValue, PackageContract.validID(operation),
                  query["method"] == .string("GET"), query["scope"] == .string("read"),
                  query["callers"] == .array([.string("view")]),
                  let path = query["path"]?.stringValue, path.utf8.allSatisfy({ $0 < 128 }),
                  let fields = query["fields"]?.strings, (1...32).contains(fields.count),
                  query["fields"]?.arrayValue?.count == fields.count, Set(fields).count == fields.count,
                  fields.allSatisfy(Self.validField) else { throw invalidProfile }
            for route in [identityPath, path] {
                guard route.hasPrefix(apiRoot + "/"), Self.validPath(route) else { throw invalidProfile }
            }
            guard Set(endpoints + [origin + identityPath, origin + path]).count == 5 else { throw invalidProfile }
            scopes = ["read": permission]
            read = Read(operation: operation, method: "GET", path: path, scope: "read", fields: fields, callers: ["view"])
        }

        // Bind every authorization-relevant field, including status. Delivery also
        // pins an epoch, so returning to old content cannot revive a revoked grant.
        for key in ["name", "nameZh", "revision"] { semantic.removeValue(forKey: key) }
        semanticDigest = try TaskBasis.fingerprint(semantic)
    }

    private static func validID(_ id: String) -> Bool {
        // Reserve both human and Agent names even without an installed client.
        // Neither a legacy GET nor an action table can claim a grouped service.
        id.wholeMatch(of: /[a-z][a-z0-9-]{0,57}/) != nil &&
        !HostCapability.isGroupProfile(id) && !EcosystemOAuthReview.requiresReview(id) &&
        !["fastmail", "outlook", "onedrive", "gmail", "gmailagent", "googledrive", "googledriveagent", "vercel", "cloudflare",
          "github", "githubapp", "notion", "imap", "smtp", "icloud", "icloudsmtp", "webdav", "rss", "chatgpt"].contains(id)
    }

    // Exact hosts only. Legacy v2-only sources keep their separate restrictions.
    // A different profile name must not reopen these API or issuer endpoints.
    private static let groupedHosts: Set<String> = [
        "api.trello.com", "api.stripe.com", "sentry.io", "discord.com", "api.telegram.org",
        "api.xero.com", "identity.xero.com", "login.xero.com", "mcp.hubspot.com"
    ]

    private static func validOrigin(_ origin: String) -> Bool {
        guard origin.hasPrefix("https://"), origin.utf8.count <= 261 else { return false }
        let host = String(origin.dropFirst(8))
        let labels = host.components(separatedBy: ".")
        guard labels.count >= 2, let tld = labels.last, tld.wholeMatch(of: /[a-z]{2,63}/) != nil,
              !["local", "localhost", "internal", "lan", "home", "invalid", "onion"].contains(tld),
              labels.allSatisfy({ $0.wholeMatch(of: /[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?/) != nil })
        else { return false }
        let reserved = ["fastmail.com", "fastmailusercontent.com", "microsoft.com", "microsoftonline.com",
                        "live.com", "google.com", "gmail.com", "googlemail.com", "googleapis.com", "vercel.com", "cloudflare.com",
                        "github.com", "notion.com", "icloud.com", "me.com", "openai.com", "chatgpt.com"]
        guard !groupedHosts.contains(host), !ReviewedRelay.Product.allCases.contains(where:{ $0.origin == origin }),
              host != "myshopify.com", !host.hasSuffix(".myshopify.com") else { return false }
        return !ComponentServiceSource.isWordPressCom(host) && !reserved.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private static func validPath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= 512 &&
        path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            $0.wholeMatch(of: /[A-Za-z0-9_-][A-Za-z0-9._~-]{0,127}/) != nil
        }
    }

    static func validField(_ field: String) -> Bool {
        guard field.utf8.allSatisfy({ $0 < 128 }), field.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]{0,63}/) != nil else { return false }
        let normalized = field.lowercased().replacingOccurrences(of: "_", with: "")
        return !["accesstoken", "refreshtoken", "idtoken", "token", "clientsecret", "password",
                 "secret", "authorization", "apikey", "cookie", "constructor", "prototype"].contains(normalized)
    }
}

extension OAuthServiceProfile {
    /// Static checks are also applied before any snapshot is available. Old
    /// packages and unrelated connectors keep the existing host contract.
    static func validateReference(_ op: CJ) throws {
        guard let profile = op["execution"]?["profile"]?["id"]?.stringValue,
              profile.hasPrefix("oauth.") else { return }
        if profile.hasPrefix("oauth.v2.") {
            try validateTableReference(op,profile:profile)
            return
        }
        let id = String(profile.dropFirst(6))
        guard validID(id), let operation = op["id"]?.stringValue, PackageContract.validID(operation),
              op["connection"] == .string(id), op["resources"] == .array([.string("service")]),
              op["availability"] == .array([.string("view")]), op["verification"] == nil,
              op["effects"]?.list.count == 2, Set(op["effects"]?.strings ?? []) == ["read", "outbound"],
              op["execution"] == .object(["adapter": .string("host"), "version": .int(1),
                  "capability": .string("service"), "action": .string("read"),
                  "profile": .object(["id": .string(profile)])]),
              op["input"] == .object(["type": .string("object"), "properties": .object([:]),
                  "required": .array([]), "additionalProperties": .bool(false)]),
              let output = op["output"], output.objectValue?.count == 4, output["type"] == .string("object"),
              output["additionalProperties"] == .bool(false), let fields = output["properties"]?.objectValue,
              (1...32).contains(fields.count), fields.keys.allSatisfy(validField),
              let required = output["required"]?.arrayValue, required.count == fields.count,
              Set(required.compactMap(\.stringValue)) == Set(fields.keys),
              fields.values.allSatisfy({ $0.objectValue?.count == 1 &&
                  ["string", "boolean", "integer", "number"].contains($0["type"]?.text ?? "") })
        else { throw invalidProfile }
    }

    static func validateConnector(_ connector: CJ, entry: String) throws {
        let operations = connector["operations"]?.list ?? []
        guard operations.contains(where: {
            $0["execution"]?["profile"]?["id"]?.stringValue?.hasPrefix("oauth.") == true
        }) else { return }
        guard connector.objectValue?.count == 3, (1...32).contains(operations.count),
              let first = operations.first, let profile = first["execution"]?["profile"]?["id"]?.stringValue,
              operations.count == 1 || profile.hasPrefix("oauth.v2."),
              Set(operations.compactMap { $0["id"]?.stringValue }).count == operations.count,
              let connections = connector["connections"]?.arrayValue, connections.count == 1,
              let connection = connections.first, connection.objectValue?.count == 2,
              connection["id"] == .string(entry), let origin = connection["origin"]?.stringValue, validOrigin(origin),
              connector["resources"] == .array([.object(["id": .string("service"), "type": .string("resource")])])
        else { throw invalidProfile }
        if profile.hasPrefix("oauth.v2."), ComponentServiceSource.reserves(origin) { throw invalidProfile }
        for op in operations {
            guard op["connection"] == .string(entry), op["execution"]?["profile"]?["id"] == .string(profile),
                  profile.hasPrefix("oauth.") else { throw invalidProfile }
            try validateReference(op)
        }
    }

    static func validateTableReference(_ op: CJ, profile: String) throws {
        let id = String(profile.dropFirst("oauth.v2.".count))
        guard validID(id), id.count <= 55, ComponentServiceSource.source(id) == nil,
              let operation = op["id"]?.stringValue, PackageContract.validID(operation),
              let action = op["execution"]?["action"]?.stringValue, ["read","create","update","delete"].contains(action),
              op["connection"] == .string(id), op["resources"] == .array([.string("service")]),
              let callers = op["availability"]?.strings, !callers.isEmpty, callers.count == Set(callers).count,
              op["availability"]?.arrayValue?.count == callers.count, op["verification"] == nil,
              Set(callers).isSubset(of:action == "read" ? ["view","agent","widget"] : ["view","agent"]),
              op["effects"]?.list.count == 2, Set(op["effects"]?.strings ?? []) == [action,"outbound"],
              op["execution"] == .object(["adapter":.string("host"),"version":.int(1),
                  "capability":.string("service"),"action":.string(action),"profile":.object(["id":.string(profile)])]),
              let input = op["input"], let output = op["output"] else { throw invalidProfile }

        func closed(_ schema: CJ, input: Bool, collection: Bool) throws {
            guard schema["type"] == .string("object"), schema["additionalProperties"] == .bool(false),
                  schema.objectValue?.count == 4, let fields = schema["properties"]?.objectValue,
                  fields.count <= 32, input || !fields.isEmpty,
                  let required = schema["required"]?.strings, schema["required"]?.arrayValue?.count == required.count,
                  Set(required).count == required.count, Set(required).isSubset(of:fields.keys) else { throw invalidProfile }
            var array = false
            for (name,spec) in fields {
                guard input ? OAuthServiceAction.validParameter(name) : Self.validField(name) else { throw invalidProfile }
                if collection, !array, spec["type"] == .string("array"), let items = spec["items"] {
                    try closed(items,input:false,collection:false)
                    array = true
                } else if !["string","number","integer","boolean"].contains(spec["type"]?.text ?? "") {
                    throw invalidProfile
                }
            }
        }
        try closed(input,input:true,collection:false)
        try closed(output,input:false,collection:true)
    }

    func matches(operation op: CJ) -> Bool {
        if !actions.isEmpty { return action(for:op) != nil }
        guard op["execution"]?["profile"]?["id"] == .string(profileID),
              op["id"] == .string(read.operation), let fields = op["output"]?["properties"]?.objectValue,
              Set(fields.keys) == Set(read.fields) else { return false }
        return (try? Self.validateReference(op)) != nil
    }

    // File selection helpers have independent H1 grants. They cannot borrow a
    // connection, invoke an HTTP method, or satisfy an OAuth operation check.
    private func localFileRead(_ op: CJ) -> Bool {
        guard native, id == "dropbox", let name = op["id"]?.stringValue,
              ["list","read"].contains(name), op["connection"] == nil,
              op["resources"] == .array([.string("folder")]), op["effects"] == .array([.string("read")]),
              op["availability"] == .array([.string("view")]) else { return false }
        return op["execution"] == .object(["adapter":.string("host"),"version":.int(1),
                                           "capability":.string("file"),"action":.string(name)])
    }

    /// The caller must also resolve this exact installation in the current
    /// workspace, and recheck the live account, binding and execution grant.
    func matches(_ installed: InstalledComponent) -> Bool {
        guard installed.installation != nil, installed.generation != nil,
              let source = installed.github, source.official,
              source.repository == repository, source.ownerID == ownerID, source.repositoryID == repositoryID,
              installed.manifest.id == component, source.version == installed.manifest.version,
              source.digest == installed.digest, source.digest == installed.source,
              let connector = installed.manifest.connectors?.first(where: { $0.id == entry }),
              let body = installed.definitions?[connector.entry],
              body["connections"]?.list.first?["origin"] == .string(origin),
              let operations = body["operations"]?.arrayValue, !operations.isEmpty,
              operations.contains(where:{ $0["execution"]?["profile"]?["id"] == .string(profileID) }),
              operations.allSatisfy({ matches(operation:$0) || localFileRead($0) })
        else { return false }
        if native {
            return body["connections"]?.list.count == 1 && body["connections"]?.list.first?["id"] == .string(id)
        }
        return (try? Self.validateConnector(body, entry: entry)) != nil
    }
}
