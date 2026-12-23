import AidesCore
import Foundation

/// Task-local driver. No connection pooling, browser credentials, alternate
/// endpoint, REST fallback, persisted technical metadata or automatic retry.
struct GmailMCPClient: Sendable {
    private static let version = "2026-07-28"
    private static let origin = "https://gmailmcp.googleapis.com"
    private let endpoint: ServiceEndpoint
    private let session: ServiceSession
    private let configuration: GmailMCPConfiguration
    private let credential: @Sendable () async throws -> String

    static func open(_ session: ServiceSession, configuration: GmailMCPConfiguration? = nil) async throws -> Self {
        guard let configuration else { throw ComponentAdapterError.unavailable }
        let route = session.route, request = session.request
        let account = try session.principal()
        guard case .specialized = route.endpoint, route.profile == "gmailagent", route.origin == origin,
              request.profile == route.profile, request.operation["id"] == .string(route.operation),
              request.caller == "agent", request.action == route.action, request.capability == "service",
              route.scopes.contains("mail.agent"), route.scopes.isSubset(of:account.scopes),
              account.origin == origin, account.method == "oauth", account.declaration == route.profile,
              !account.expired, !account.privateNetwork, account.endpoint == nil else {
            throw ComponentAdapterError.denied
        }
        try ContentUse.authorize(request, account:account)
        return try await Self(session, configuration:configuration) {
            try await request.accountSecret(account, requiring:route.scopes)
        }
    }

    #if DEBUG
    static func fixture(_ session: ServiceSession, configuration: GmailMCPConfiguration) async throws -> Self {
        try await Self(session, configuration:configuration) { "synthetic-mcp-access" }
    }
    #endif

    private init(_ session: ServiceSession, configuration: GmailMCPConfiguration,
                 credential: @escaping @Sendable () async throws -> String) async throws {
        self.endpoint = try ServiceEndpoint(official:Self.origin + "/mcp/v1")
        self.configuration = configuration
        self.session = session
        self.credential = credential
        let result = try await rpc("server/discover")
        guard result["supportedVersions"]?.arrayValue?.contains(.string(Self.version)) == true,
              result["capabilities"]?["tools"]?.objectValue != nil else { throw ComponentAdapterError.unavailable }
    }

    private func check() async throws {
        try Task.checkCancellation()
        try configuration.validate()
        if let lease = configuration.lease { try await lease() }
        else { try await session.check() }
    }

    private func verify(_ command: GmailMCPCommand) async throws {
        guard let pin = configuration.pins[command.name], pin.wholeMatch(of:/[0-9a-f]{64}/) != nil else {
            throw ComponentAdapterError.unavailable
        }
        let list = try await rpc("tools/list")
        guard list["nextCursor"] == nil, let tools = list["tools"]?.arrayValue, (1...128).contains(tools.count)
        else { throw ComponentAdapterError.unavailable }
        let names = tools.compactMap { $0["name"]?.stringValue }
        guard names.count == tools.count, Set(names).count == names.count,
              let descriptor = tools.first(where:{ $0["name"] == .string(command.name) }),
              let schema = descriptor["inputSchema"], schema["type"] == .string("object"),
              !Self.mirrorsInput(schema),
              try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(descriptor)) == pin
        else { throw ComponentAdapterError.conflict }
    }

    // Never mirror Gmail arguments into headers or trust custom MCP extensions.
    private static func mirrorsInput(_ schema: CJ) -> Bool {
        switch schema {
        case .object(let fields): fields["x-mcp-header"] != nil || fields.values.contains(where:mirrorsInput)
        case .array(let rows): rows.contains(where:mirrorsInput)
        default: false
        }
    }

    // The trusted presenter must honor task cancellation and dismiss the
    // question. Never leave unattended approvals live across a grant change.
    private func ask(_ form: GmailMCPForm, until deadline: ContinuousClock.Instant) async throws -> String? {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask { try await configuration.ask(form) }
            group.addTask {
                while ContinuousClock.now < deadline && Date.now < form.expiresAt {
                    try await Task.sleep(for:.seconds(1))
                    try await check()
                }
                throw ComponentAdapterError.denied
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    func confirm(_ review: String, saving: Bool) async throws {
        try await check()
        let form = try GmailMCPForm(review:review,operationID:session.request.id,saving:saving)
        let deadline = ContinuousClock.now.advanced(by:.seconds(300))
        guard try await ask(form,until:deadline) == "ALLOW_ONCE", ContinuousClock.now < deadline,
              Date.now < form.expiresAt else { throw ComponentAdapterError.denied }
        try await check()
    }

    func call(_ command: GmailMCPCommand, revalidate: (() async throws -> Void)? = nil) async throws -> CJ {
        let route = session.route
        try command.authorize(operation:route.operation,action:route.action,scopes:route.scopes)
        if case .change(_, let change) = command {
            guard session.request.input["change"] == .string(change.rawValue) else { throw ComponentAdapterError.denied }
        }
        let original: [String:CJ] = ["name":.string(command.name), "arguments":try command.arguments()]
        try await revalidate?()
        try await verify(command)
        if command.mutating { try await session.beginSpecializedMutation() }
        var paused = false
        do {
            var result = try await rpc("tools/call", original)
            let prompted = result["resultType"] == .string("input_required")
            if prompted {
                paused = true
                guard let state = result["requestState"]?.stringValue, (1...65_536).contains(state.utf8.count)
                else { throw ComponentAdapterError.invalid }
                let form = try GmailMCPForm(result,operationID:session.request.id,tool:command.name)
                let deadline = ContinuousClock.now.advanced(by:.seconds(300))
                let answer = try await ask(form,until:deadline)
                try await check()
                var continuation = original
                continuation["requestState"] = .string(state)
                continuation["inputResponses"] = try form.response(answer)
                try await revalidate?()
                try await verify(command)
                guard ContinuousClock.now < deadline, Date.now < form.expiresAt else {
                    throw ComponentAdapterError.denied
                }
                paused = false
                result = try await rpc("tools/call", continuation, expiresAt:form.expiresAt)
                if result["resultType"] == .string("input_required") {
                    paused = true
                    throw ComponentAdapterError.conflict
                }
            }
            guard result["resultType"] == .string("complete"), result["inputRequests"] == nil,
                  result["requestState"] == nil else { throw ComponentAdapterError.invalid }
            if result["isError"] == .bool(true) {
                // Only an explicit policy denial proves a write could not have run.
                let error = result["_meta"]?["google.com/error"]
                if error?["details"]?.arrayValue?.contains(where:{ detail in
                    detail["domain"] == .string("mcp.googleapis.com") &&
                    (detail["reason"] == .string("UserDeniedAction") || detail["reason"] == .string("AdminPolicyBlock"))
                }) == true {
                    paused = true
                    throw ComponentAdapterError.denied
                }
                throw ComponentAdapterError.failed
            }
            guard result["isError"] == nil || result["isError"] == .bool(false),
                  result["_meta"]?["google.com/error"] == nil,
                  let content = result["structuredContent"] else { throw ComponentAdapterError.invalid }
            // Google documents trash as requiring an individual decision.
            // A contradictory success cannot be verified and must not be retried.
            if case .trash = command, !prompted { throw ComponentAdapterError.unknown }
            let projected = try command.projection(content)
            try await check()
            return projected
        } catch {
            if command.mutating {
                if paused || error is GmailMCPError {
                    session.rejectSpecializedMutation()
                } else {
                    session.uncertainSpecializedMutation()
                    throw ComponentAdapterError.unknown
                }
            }
            throw error
        }
    }

    private func rpc(_ method: String, _ fields: [String:CJ] = [:], expiresAt: Date? = nil) async throws -> CJ {
        try await check()
        let id = UUID().uuidString
        var params = fields
        params["_meta"] = .object([
            "io.modelcontextprotocol/protocolVersion":.string(Self.version),
            "io.modelcontextprotocol/clientInfo":.object(["name":.string("Aides"),"version":.string("1")]),
            "io.modelcontextprotocol/clientCapabilities":.object(["elicitation":.object(["form":.object([:])])])
        ])
        let body = try JSONEncoder.sortedComponent(.object(["jsonrpc":.string("2.0"), "id":.string(id),
                                                           "method":.string(method), "params":.object(params)]))
        guard body.count <= 512 << 10 else { throw ComponentAdapterError.limit }
        let access = try await credential()
        guard !access.isEmpty, access.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ComponentAdapterError.denied
        }
        var headers = ["Authorization":"Bearer " + access, "Accept":"application/json, text/event-stream",
                       "Content-Type":"application/json", "MCP-Protocol-Version":Self.version, "Mcp-Method":method]
        headers["Mcp-Name"] = fields["name"]?.stringValue
        try await check()
        try await configuration.quota?.reserve()
        if let expiresAt, Date.now >= expiresAt { throw ComponentAdapterError.denied }
        let response = try await session.transport.send(endpoint,url:endpoint.url(),method:"POST",
            headers:headers,body:body,limit:2 << 20,timeout:30)
        if response.status == 429 { await configuration.quota?.throttle(response.retryAfter) }
        try await check()
        return try GmailMCPResponse.result(response,id:id,access:access,state:fields["requestState"]?.stringValue)
    }
}
