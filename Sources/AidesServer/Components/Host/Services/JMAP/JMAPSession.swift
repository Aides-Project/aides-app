import AidesCore
import Foundation

enum JMAPError: Error, Equatable {
    case cannotCalculateChanges, rateLimited(Int?), rejected
}

enum JMAPKind: String, Sendable {
    case mailbox = "Mailbox", email = "Email", thread = "Thread"
    case identity = "Identity", emailSubmission = "EmailSubmission"

    var submission: Bool { self == .identity || self == .emailSubmission }
}

/// Trust only the primary personal mail store. A shared account in the same
/// Session document does not inherit this connection's approval.
struct JMAPSession: Sendable {
    static let core = "urn:ietf:params:jmap:core"
    static let blob = "urn:ietf:params:jmap:blob"
    static let mail = "urn:ietf:params:jmap:mail"
    static let submission = "urn:ietf:params:jmap:submission"
    static let origin = "https://api.fastmail.com"
    let endpoint: ServiceEndpoint
    let api: URL
    let upload: URL
    let download: ServiceEndpoint?
    let typeKey: String
    let accountID: String
    let writable: Bool
    let canSubmit: Bool
    let blobGet: Bool
    let limits: CJ

    static func discover(access: String, transport: ServiceTransport, submission required: Bool,
                         check: @escaping @Sendable () async throws -> Void) async throws -> Self {
        let endpoint = try ServiceEndpoint(official: origin + "/jmap")
        let response = try await transport.send(endpoint, url: endpoint.url(segments: ["session"]),
            method: "GET", headers: ["Authorization": "Bearer " + access, "Accept": "application/json"],
            beforeWrite: check)
        let doc = try json(response)
        guard let capabilities = doc["capabilities"], let limits = capabilities[core], limits.objectValue != nil,
              capabilities[mail]?.objectValue != nil, let id = doc["primaryAccounts"]?[mail]?.stringValue,
              validID(id), let account = doc["accounts"]?[id], account["isPersonal"] == .bool(true),
              let readOnly = account["isReadOnly"]?.boolValue,
              let available = account["accountCapabilities"], available[mail]?.objectValue != nil
        else { throw ComponentAdapterError.denied }
        for key in ["maxCallsInRequest","maxSizeRequest","maxObjectsInGet","maxObjectsInSet","maxSizeUpload"]
            where limits[key] != nil {
            guard let value = limits[key]?.intValue, value > 0 else { throw ComponentAdapterError.invalid }
        }
        let canSubmit = capabilities[submission]?.objectValue != nil &&
            available[submission]?.objectValue != nil && doc["primaryAccounts"]?[submission] == .string(id)
        guard !required || canSubmit else { throw ComponentAdapterError.denied }

        // Exact level-1 templates only. Never follow a redirect, interpret
        // query parameters, expand arbitrary templates, or accept wildcards.
        let base = origin + "/jmap"
        guard let api = doc["apiUrl"]?.stringValue, [base + "/api", base + "/api/"].contains(api),
              let upload = doc["uploadUrl"]?.stringValue,
              [base + "/upload/{accountId}/", base + "/upload/{accountId}"].contains(upload),
              let download = doc["downloadUrl"]?.stringValue else { throw ComponentAdapterError.denied }
        let key = download.hasSuffix("?type={type}") ? "type" : "accept"
        let roots = [base, "https://www.fastmailusercontent.com/jmap"].map { $0 + "/download" }
        guard let root = roots.first(where: { download == $0 + "/{accountId}/{blobId}/{name}?\(key)={type}" })
        else { throw ComponentAdapterError.denied }
        return try Self(endpoint: endpoint, api: endpoint.validate(api),
                        upload: endpoint.validate(upload.replacingOccurrences(of: "{accountId}", with: id)),
                        download: root == base + "/download" ? ServiceEndpoint(official: root) : nil, typeKey: key, accountID: id,
                        writable: !readOnly, canSubmit: canSubmit,
                        blobGet: capabilities[blob] == .object([:]) && available[blob]?.objectValue != nil,
                        limits: limits)
    }

    static func validID(_ id: String) -> Bool {
        (1...255).contains(id.utf8.count) && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func json(_ response: ServiceResponse, status: Int = 200) throws -> CJ {
        if response.status == 429 { throw JMAPError.rateLimited(response.retryAfter) }
        try response.requireSuccess()
        guard response.status == status,
              response.headers["content-type"]?.lowercased().split(separator: ";").first == "application/json",
              let result = try? ComponentJSONDocument.decode(response.body, path: "JMAP")
        else { throw ComponentAdapterError.invalid }
        return result
    }
}

/// Server-only driver. Credentials are acquired through the live grant before
/// each request, never from a component, an input, or a previous page.
struct JMAPClient: Sendable {
    let service: JMAPSession
    let transport: ServiceTransport
    let scopes: Set<String>
    let action: String
    let session: ServiceSession?
    let check: @Sendable () async throws -> Void
    private let credential: @Sendable () async throws -> String

    static func verify(access: String, transport: ServiceTransport, submission: Bool,
                       check: @escaping @Sendable () async throws -> Void = {}) async throws -> String {
        try await JMAPSession.discover(access: access, transport: transport, submission: submission, check: check).accountID
    }

    static func open(_ session: ServiceSession) async throws -> Self {
        let account = try session.principal()
        guard case .specialized = session.route.endpoint, session.route.profile == "fastmail",
              account.origin == JMAPSession.origin, account.method == "oauth", account.declaration == "fastmail",
              account.endpoint == nil, !account.privateNetwork else { throw ComponentAdapterError.denied }
        return try await Self(subject: account.subject, action: session.route.action, scopes: session.route.scopes,
                              transport: session.transport, session: session, check: { try await session.check() }) {
            try await session.request.accountSecret(account, requiring: session.route.scopes)
        }
    }

    private init(subject: String, action: String, scopes: Set<String>, transport: ServiceTransport,
                 session: ServiceSession? = nil, check: @escaping @Sendable () async throws -> Void,
                 credential: @escaping @Sendable () async throws -> String) async throws {
        try await check()
        let discovery = try await JMAPSession.discover(access: credential(), transport: transport,
                                                       submission: scopes.contains("mail.send"), check: check)
        try await check()
        guard discovery.accountID == subject else { throw ComponentAdapterError.denied }
        self.service = discovery
        self.transport = transport
        self.action = action
        self.session = session
        self.scopes = scopes
        self.check = check
        self.credential = credential
    }

    func authorization() async throws -> String {
        let access = try await credential()
        try await check()
        return "Bearer " + access
    }

    #if DEBUG
    static func fixture(subject: String, action: String, scopes: Set<String>, transport: ServiceTransport,
                        session: ServiceSession? = nil, check: @escaping @Sendable () async throws -> Void = {}) async throws -> Self {
        try await Self(subject: subject, action: action, scopes: scopes, transport: transport,
                       session: session, check: check, credential: { "fixture" })
    }
    #endif
}
