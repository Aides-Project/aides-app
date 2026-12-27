import AidesCore
import Foundation

/// Task-local driver. No connection pooling, browser credentials, alternate
/// endpoint, REST fallback, persisted technical metadata or automatic retry.
struct WorkspaceMCPClient: Sendable {
    private static let version = "2026-07-28"
    /// A generic service transport call cannot impersonate this protocol.
    struct DrivePermit: Sendable { fileprivate init() {} }

    private enum Provider: Sendable, Equatable {
        case gmail, drive, selfMode(WorkspaceMCPProduct)

        var origin: String {
            switch self {
            case .gmail: "https://gmailmcp.googleapis.com"
            case .drive: "https://drivemcp.googleapis.com"
            case .selfMode(let product): product.origin
            }
        }

        var url: String {
            if case .selfMode(let product) = self { return product.url }
            return origin + "/mcp/v1"
        }

        var supportsForms: Bool {
            if case .selfMode = self { return false }
            return true
        }
    }
    private let provider: Provider
    private let endpoint: ServiceEndpoint
    private let session: ServiceSession
    private let configuration: GmailMCPConfiguration
    private let credential: @Sendable () async throws -> String

    static func open(_ session: ServiceSession, configuration: GmailMCPConfiguration? = nil) async throws -> Self {
        guard let configuration else { throw ComponentAdapterError.unavailable }
        let route = session.route, request = session.request
        let account = try session.principal()
        guard case .specialized = route.endpoint, route.profile == "gmailagent", route.origin == Provider.gmail.origin,
              request.profile == route.profile, request.operation["id"] == .string(route.operation),
              request.caller == "agent", request.action == route.action, request.capability == "service",
              request.selector == nil, request.binding.entry == route.profile, account.entry == route.profile,
              request.localModel == true, account.scopes.contains("mail.local"), !account.scopes.contains("mail.cloud"),
              configuration.lease != nil, configuration.quota != nil,
              Set(configuration.pins.keys) == GmailAgentReview.tools,
              route.scopes.contains("mail.agent"), route.scopes.isSubset(of:account.scopes),
              account.origin == Provider.gmail.origin, account.method == "oauth", account.declaration == route.profile,
              !account.expired, !account.privateNetwork, account.endpoint == nil else {
            throw ComponentAdapterError.denied
        }
        try ContentUse.authorize(request, account:account)
        return try await Self(session, configuration:configuration) {
            try await request.accountSecret(account, requiring:route.scopes)
        }
    }

    static func drive(_ session: ServiceSession, configuration: GmailMCPConfiguration) async throws -> Self {
        let account = try session.principal()
        let route = session.route, request = session.request
        guard case .specialized = route.endpoint, route.profile == "googledriveagent",
              route.origin == Provider.drive.origin, request.profile == route.profile,
              request.operation["id"] == .string(route.operation), request.caller == "agent",
              request.action == "read", route.action == "read", request.capability == "service",
              request.localModel == true, request.selector == nil,
              route.scopes.isSuperset(of:["drive.agent","drive.list","drive.local"]),
              route.scopes.isSubset(of:account.scopes), account.origin == route.origin,
              account.method == "oauth", account.declaration == route.profile, account.entry == route.profile,
              !account.expired, !account.privateNetwork, account.endpoint == nil, configuration.lease != nil
        else { throw ComponentAdapterError.denied }
        try ContentUse.authorize(request, account:account)
        return try await Self(session, configuration:configuration, provider:.drive) {
            try await request.accountSecret(account, requiring:route.scopes)
        }
    }

    #if DEBUG
    static func fixture(_ session: ServiceSession, configuration: GmailMCPConfiguration) async throws -> Self {
        try await Self(session, configuration:configuration) { "synthetic-mcp-access" }
    }
    static func driveFixture(_ session: ServiceSession, configuration: GmailMCPConfiguration) async throws -> Self {
        try await Self(session, configuration:configuration, provider:.drive) { "synthetic-mcp-access" }
    }
    static func workspaceFixture(_ session: ServiceSession, product: WorkspaceMCPProduct,
                                 configuration: GmailMCPConfiguration, tool: String,
                                 arguments: [String:CJ]) async throws -> CJ {
        try await workspace(session,product:product,configuration:configuration,access:"synthetic-mcp-access",
                            tool:tool,arguments:arguments)
    }
    #endif

    fileprivate static func workspace(_ session: ServiceSession, product: WorkspaceMCPProduct,
                                      configuration: GmailMCPConfiguration, access: String,
                                      tool: String, arguments: [String:CJ]) async throws -> CJ {
        let rule = try product.authorize(tool:tool,on:session.route)
        guard configuration.lease != nil, configuration.quota != nil, configuration.pins[tool] != nil,
              Set(configuration.pins.keys).isSubset(of:product.tools.keys),
              arguments.keys.allSatisfy({ !$0.hasPrefix("_") && !["requestState","inputResponses"].contains($0) })
        else { throw ComponentAdapterError.denied }
        let client = try await Self(session,configuration:configuration,provider:.selfMode(product)) { access }
        return try await client.invoke(name:tool,arguments:.object(arguments),mutating:rule.action != "read",
            requiresPrompt:false,revalidate:nil,project:{ content in
                guard content.objectValue != nil else { throw ComponentAdapterError.invalid }
                return content
            })
    }

    private init(_ session: ServiceSession, configuration: GmailMCPConfiguration,
                 provider: Provider = .gmail, credential: @escaping @Sendable () async throws -> String) async throws {
        self.provider = provider
        self.endpoint = try ServiceEndpoint(official:provider.url)
        self.configuration = configuration
        self.session = session
        self.credential = credential
        let result = try await rpc("server/discover")
        guard result["supportedVersions"]?.arrayValue?.contains(.string(Self.version)) == true,
              result["capabilities"]?["tools"]?.objectValue != nil else { throw ComponentAdapterError.unavailable }
    }

    func check() async throws {
        try Task.checkCancellation()
        try configuration.validate()
        if let lease = configuration.lease { try await lease() }
        else { try await session.check() }
    }

    private func verify(_ name: String) async throws {
        guard let pin = configuration.pins[name], pin.wholeMatch(of:/[0-9a-f]{64}/) != nil else {
            throw ComponentAdapterError.unavailable
        }
        let list = try await rpc("tools/list")
        guard list["nextCursor"] == nil, let tools = list["tools"]?.arrayValue, (1...128).contains(tools.count)
        else { throw ComponentAdapterError.unavailable }
        let names = tools.compactMap { $0["name"]?.stringValue }
        guard names.count == tools.count, Set(names).count == names.count,
              Set(configuration.pins.keys).isSubset(of:names)
        else { throw ComponentAdapterError.conflict }
        // Verify the entire reviewed surface before every call and resume.
        // Additional server capabilities are inert and never become grants.
        for descriptor in tools {
            guard let key = descriptor["name"]?.stringValue, let expected = configuration.pins[key] else { continue }
            guard let schema = descriptor["inputSchema"], schema["type"] == .string("object"),
                  !Self.mirrorsInput(schema),
                  try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(descriptor)) == expected
            else { throw ComponentAdapterError.conflict }
        }
    }

    // Never mirror Workspace arguments into headers or trust custom MCP extensions.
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

    func confirm(_ review: String, saving: Bool, bodyBytes: Int) async throws {
        try await check()
        guard provider == .gmail else { throw ComponentAdapterError.denied }
        let form = try GmailMCPForm(review:review,operationID:session.request.id,saving:saving,bodyBytes:bodyBytes)
        let deadline = ContinuousClock.now.advanced(by:.seconds(300))
        guard try await ask(form,until:deadline) == "ALLOW_ONCE", ContinuousClock.now < deadline,
              Date.now < form.expiresAt else { throw ComponentAdapterError.denied }
        try await check()
    }

    func call(_ command: GmailMCPCommand, revalidate: (() async throws -> Void)? = nil) async throws -> CJ {
        let route = session.route
        guard provider == .gmail else { throw ComponentAdapterError.denied }
        try command.authorize(operation:route.operation,action:route.action,scopes:route.scopes)
        if case .change(_, let change) = command {
            guard session.request.input["change"] == .string(change.rawValue) else { throw ComponentAdapterError.denied }
        }
        let trash: Bool
        if case .trash = command { trash = true } else { trash = false }
        return try await invoke(name:command.name, arguments:command.arguments(), mutating:command.mutating,
                                requiresPrompt:trash, revalidate:revalidate, project:command.projection)
    }

    func callDrive(_ command: DriveMCPCommand) async throws -> DriveMCPCommand.Result {
        guard provider == .drive else { throw ComponentAdapterError.denied }
        return try await invoke(name:command.name, arguments:command.arguments(for:session.route),
                                mutating:false, requiresPrompt:false, revalidate:nil, project:command.project)
    }

    private func invoke<Value: Sendable>(name: String, arguments: CJ, mutating: Bool, requiresPrompt: Bool,
                                         revalidate: (() async throws -> Void)?,
                                         project: (CJ) throws -> Value) async throws -> Value {
        let original: [String:CJ] = ["name":.string(name), "arguments":arguments]
        try await revalidate?()
        try await verify(name)
        if mutating { try await session.beginSpecializedMutation() }
        var paused = false
        do {
            var result = try await rpc("tools/call", original)
            let prompted = result["resultType"] == .string("input_required")
            if prompted {
                // Self mode has no elicitation contract. No resume or endpoint upgrade.
                guard provider.supportsForms else { throw ComponentAdapterError.denied }
                guard result["structuredContent"] == nil, result["content"] == nil,
                      result["isError"] == nil, result["_meta"]?["google.com/error"] == nil
                else { throw ComponentAdapterError.invalid }
                paused = true
                guard let state = result["requestState"]?.stringValue, (1...65_536).contains(state.utf8.count)
                else { throw ComponentAdapterError.invalid }
                let form = try GmailMCPForm(result,operationID:session.request.id,tool:name)
                let deadline = ContinuousClock.now.advanced(by:.seconds(300))
                let answer = try await ask(form,until:deadline)
                try await check()
                var continuation = original
                continuation["requestState"] = .string(state)
                if answer == "DENY_ONCE" || answer == nil {
                    // Tell the service the user refused. Never consume any data
                    // returned after refusal, including contradictory success.
                    continuation["inputResponses"] = form.refusal(dismissed:answer == nil)
                    try await verify(name)
                    guard ContinuousClock.now < deadline else { throw ComponentAdapterError.denied }
                    _ = try? await rpc("tools/call", continuation, expiresAt:form.expiresAt)
                    throw ComponentAdapterError.denied
                }
                continuation["inputResponses"] = try form.response(answer)
                try await revalidate?()
                try await verify(name)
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
                if provider == .drive { throw DriveMCPError.restricted }
                throw ComponentAdapterError.failed
            }
            guard result["isError"] == nil || result["isError"] == .bool(false),
                  result["_meta"]?["google.com/error"] == nil,
                  let content = result["structuredContent"] else { throw ComponentAdapterError.invalid }
            // Google documents trash as requiring an individual decision.
            // A contradictory success cannot be verified and must not be retried.
            if requiresPrompt, !prompted { throw ComponentAdapterError.unknown }
            let projected = try project(content)
            try await check()
            return projected
        } catch {
            if mutating {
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
            "io.modelcontextprotocol/clientCapabilities":provider.supportsForms
                ? .object(["elicitation":.object(["form":.object([:])])]) : .object([:])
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
        try await configuration.quota?.reserve(tool:fields["name"]?.stringValue)
        if let expiresAt, Date.now >= expiresAt { throw ComponentAdapterError.denied }
        let response = try await session.transport.send(endpoint,url:endpoint.url(),method:"POST",
            headers:headers,body:body,limit:2 << 20,timeout:30,drivePermit:DrivePermit(),beforeWrite:{
                try await check()
                if let expiresAt, Date.now >= expiresAt { throw ComponentAdapterError.denied }
            })
        if response.status == 429 { await configuration.quota?.throttle(response.retryAfter) }
        try await check()
        return try GmailMCPResponse.result(response,id:id,access:access,state:fields["requestState"]?.stringValue)
    }
}

extension ServiceSession {
    /// Service adapters construct the arguments and validate the selected
    /// resource and projected response. No URL or token crosses this API.
    func workspaceMCP(tool: String, arguments: [String:CJ]) async throws -> CJ {
        guard let product = WorkspaceMCPProduct.allCases.first(where:{ $0.agent == route.profile })
        else { throw ComponentAdapterError.denied }
        _ = try product.authorize(tool:tool,on:route)
        let account = try principal()
        guard request.profile == product.agent, request.operation["id"] == .string(route.operation),
              request.operation["connection"] == .string(product.agent),
              request.caller == "agent", request.localModel == true, request.capability == "service",
              request.binding.entry == product.agent, request.action == route.action,
              let selected = request.selector, !selected.isEmpty,
              request.settings["resources"]?.strings.contains(where:{ $0.utf8.elementsEqual(selected.utf8) }) == true,
              let purpose = request.purposeGrant, purpose.allowed == route.uses,
              account.entry == product.agent, account.declaration == product.agent, account.origin == product.origin,
              account.method == "oauth", !account.expired, account.endpoint == nil, !account.privateNetwork,
              route.scopes.isSubset(of:account.scopes), let host = request.host
        else { throw ComponentAdapterError.denied }
        try ContentUse.authorize(request,account:account)
        let (review,provider) = try WorkspaceMCPReview.resolve(product,tool:tool)
        let check: @Sendable () async throws -> Void = {
            try await self.check()
            try review.validate(provider,tool:tool)
            let state = await request.store.snapshot()
            guard let live = try DataPurposePolicy.grant(for:request.operation,binding:request.binding,
                                                         state:state,resource:selected),
                  live.sources == purpose.sources, live.expiresAt > .now,
                  live.allowed.isSuperset(of:purpose.allowed),
                  purpose.permits(.localModel,current:live.sources),
                  let current = await OAuthCoordinator.current.profile(for:account,in:state),
                  current.sameAuthorization(as:provider) else { throw ComponentAdapterError.denied }
            try provider.requireCurrent(for:account,in:state)
        }
        try await check()
        let access = try await request.accountSecret(account,requiring:route.scopes,workspace:WorkspaceMCPClient.DrivePermit())
        let vault = HostAccountVault(host:host)
        let version = try vault.read(account).version
        let configuration = GmailMCPConfiguration(pins:review.pins,reviewedAt:review.firstObtained,
            ask:{ _ in throw ComponentAdapterError.denied },quota:review.quota,lease:{
                try await check()
                let secret = try vault.read(account)
                guard !secret.expired, secret.refreshPending != true, secret.version == version,
                      secret.access == access, provider.accepts(secret,for:account)
                else { throw ComponentAdapterError.denied }
            })
        do {
            return try await WorkspaceMCPClient.workspace(self,product:product,configuration:configuration,
                access:access,tool:tool,arguments:arguments)
        } catch is GmailMCPError {
            throw ComponentAdapterError.unavailable
        }
    }
}
