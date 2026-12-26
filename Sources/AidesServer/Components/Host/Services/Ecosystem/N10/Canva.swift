import AidesCore
import Foundation

/// Each invocation uses the host's installed OAuth context, never a developer MCP endpoint.
enum EcoN10: MCPAuthorizationSource {
    struct Approval: Sendable {
        let oauth: MCPAuthorization
        let pins: [CanvaTool:String]
        init(oauth: MCPAuthorization, pins: [CanvaTool:String]) throws {
            guard oauth.id == "canva", oauth.hasInstallerReview, case .metadata = oauth.client,
                  oauth.resource == "https://api.canva.com/connect/v1/mcp",
                  Set(pins.keys) == Set(CanvaTool.allCases),
                  pins.values.allSatisfy({ $0.wholeMatch(of: /[a-f0-9]{64}/) != nil })
            else { throw ComponentAdapterError.denied }
            self.oauth = oauth
            self.pins = pins
        }
    }
    // Awaiting public-client registration, team-scoped subject proof and descriptor review.
    private static let approval: Approval? = nil
    static var reviewedMCP: [MCPAuthorization] { approval.map { [$0.oauth] } ?? [] }

    static func route(_ operation: String, _ inputs: Set<String>, _ action: String = "read",
                      _ extra: Set<String> = []) -> ServiceRoute {
        ServiceRoute(profile:"canva",operation:operation,action:action,origin:"https://api.canva.com",
                     endpoint:.official("https://api.canva.com"),methods:["oauth"],scopes:extra.union(["read"]),
                     callers:operation == "status" ? ["widget"] : ["view"],inputs:inputs,
                     optionalScopes:operation == "generate" ? ["brand"] : [],
                     uses:operation == "export" ? CanvaExport.required : [.display])
    }
    static let routes = [
        route("status",[]), route("search",["query","batch"]), route("inspect",["id","page"]),
        route("generate",["brief"],"create",["generate"]),
        route("create",["job","candidate"],"create",["generate","write"]),
        route("copy",["id","version"],"create",["write"]),
        route("start",["id","page","version"],"update",["write"]),
        route("stage",["id","page","before","after"],"update",["write"]),
        route("commit",["id","page","review","before","after"],"update",["write"]),
        route("cancel",["id","page"],"update",["write"]),
        route("formats",["id","page"],"read",["export"]),
        route("export",["id","page","version","format","directory"],"create",["export"])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let r = session.request, a = try session.principal(), op = session.route.operation
        guard let approval, let generation = r.binding.generation, a.entry == "canva", a.declaration == "canva", r.binding.entry == "canva",
              let selector = r.selector, r.settings["resources"] == .array([.string(selector)]),
              r.purposeGrant?.allowed.contains(.display) == true, r.caller == (op == "status" ? "widget" : "view"),
              Set(r.input.objectValue?.keys.map { $0 } ?? []) == session.route.inputs
        else { throw ComponentAdapterError.denied }
        let scope = try CanvaScope(selector, subject:a.subject)
        if op == "generate", scope.brand != nil, !session.route.scopes.contains("brand") {
            throw ComponentAdapterError.denied
        }
        let state = await r.store.snapshot()
        guard let lease = r.accountLease, let package = state.installed?[r.binding.component]?.generation,
              let target = r.target, a.installation.uuidString == r.binding.component
        else { throw ComponentAdapterError.denied }
        let key = try TaskBasis.fingerprint(CJ.array([.id(a.workspace),.id(a.owner),.id(a.installation),.id(a.id),
            .id(a.generation),.id(r.binding.id),.id(generation),.int(r.binding.version),
            .id(r.binding.area),.id(target),.id(package),.id(r.device),.string(selector),.id(lease),
            .string(state.components.areaEpochs?[r.binding.area]?.uuidString ?? "")]))
        try await session.check()
        if op == "status" { return await CanvaDesk.shared.status(key) }
        if op == "export" { _ = try await CanvaExport.destination(session) }
        let api = CanvaAPI(scope:scope, exchange:{ tool, arguments in
            guard let pin = approval.pins[tool] else { throw ComponentAdapterError.unavailable }
            try await CanvaDesk.shared.allow(ComponentAdapterHost.digest(Data(a.subject.utf8)), tool)
            let result = try await session.remoteMCP(path:["connect","v1","mcp"],tool:tool.rawValue,
                schemaDigest:pin,arguments:arguments,readOnly:tool.readOnly)
            return try CanvaAPI.decode(result)
        }, deliver:{ ticket,format in
            try await CanvaExport.download(session,ticket:ticket,format:format)
        })
        return try await CanvaDesk.shared.run(key, subject:ComponentAdapterHost.digest(Data(a.subject.utf8)), operation:op, input:r.input, api:api)
    }
}

enum CanvaTool: String, CaseIterable, Sendable {
    case folder = "list-folder-items", design = "get-design", pages = "get-design-pages", kits = "list-brand-kits"
    case generate = "generate-design", create = "create-design-from-candidate", copy = "copy-design"
    case start = "start-editing-transaction", stage = "perform-editing-operations"
    case commit = "commit-editing-transaction", cancel = "cancel-editing-transaction"
    case content = "get-design-content", formats = "get-export-formats", export = "export-design"
    var readOnly: Bool {
        switch self {
        case .folder,.design,.pages,.kits,.content,.formats: true
        default: false
        }
    }
}

struct CanvaScope: Sendable {
    let team, user, folder: String
    let brand: String?
    init(_ selector: String, subject: String) throws {
        let parts = selector.components(separatedBy:"/"), owner = subject.components(separatedBy:":")
        guard parts.count == 3, owner.count == 2, parts[0] == owner[0],
              (parts + owner).allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9_-]{1,100}/) != nil })
        else { throw ComponentAdapterError.denied }
        team = parts[0]
        user = owner[1]
        folder = parts[1]
        brand = parts[2] == "none" ? nil : parts[2]
    }
}

/// Only short-lived operational proofs live here. Never persist prompts, artwork,
/// links, download capabilities, text runs or the contents of a Brand Kit.
actor CanvaDesk {
    static let shared = CanvaDesk()
    private var work = [String:CanvaWork]()
    private var active = Set<String>()
    private var backoff = [String:(Date,Int)]()
    private var recent = [String:[(Date,CanvaTool)]]()

    func allow(_ user: String, _ tool: CanvaTool) throws {
        let now = Date()
        guard (backoff[user]?.0 ?? .distantPast) < now else { throw ComponentAdapterError.limit }
        recent = recent.compactMapValues { values in
            let live = values.filter { now.timeIntervalSince($0.0) < 60 }
            return live.isEmpty ? nil : live
        }
        backoff = backoff.filter { now.timeIntervalSince($0.value.0) < 900 }
        let live = recent[user,default:[]]
        guard live.count < 300, live.filter({ $0.1 == tool }).count < (tool.readOnly ? 100 : tool == .stage ? 50 : 20)
        else { throw ComponentAdapterError.limit }
        recent[user] = live + [(now,tool)]
    }

    func status(_ key: String) -> CJ {
        guard let item = work[key], item.until > .now else {
            work[key] = nil
            return .object(["items":.array([])])
        }
        return .object(["items":.array([.object(["status":.string(item.status),
            "expires":.string(item.until.ISO8601Format())])])])
    }

    func run(_ key: String, subject: String, operation: String, input: CJ, api: CanvaAPI) async throws -> CJ {
        guard active.insert(key).inserted else { throw ComponentAdapterError.conflict }
        defer { active.remove(key) }
        work = work.filter { $0.value.until > .now }
        guard work.count < 128 || work[key] != nil else { throw ComponentAdapterError.limit }
        var state = work[key] ?? CanvaWork()
        if work[key] == nil {
            let expiry = state.until
            Task {
                try? await Task.sleep(for:.seconds(max(0,expiry.timeIntervalSinceNow)))
                if work[key]?.until == expiry { work[key] = nil }
            }
        }
        do {
            let result = try await state.run(operation,input,api)
            if state.until > .now { work[key] = state }
            backoff[subject] = nil
            return result
        } catch {
            if state.until > .now { work[key] = state }
            if (error as? ComponentAdapterError) == .limit || (error as? ComponentAdapterError) == .unknown {
                guard (backoff[subject]?.0 ?? .distantPast) < .now else { throw error }
                let delay = min((backoff[subject]?.1 ?? 15) * 2,900)
                backoff[subject] = (Date().addingTimeInterval(Double(delay)),delay)
            }
            throw error
        }
    }
}
