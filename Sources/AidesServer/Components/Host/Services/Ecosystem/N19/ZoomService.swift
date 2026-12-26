import AidesCore
import Foundation

enum EcoN19: MCPAuthorizationSource {
    static var reviewedMCP: [MCPAuthorization] {
        guard let review = ZoomMCP.review, review.oauth.id == "zoomagent",
              review.oauth.scopes == ZoomMCP.scopes, review.oauth.hasInstallerReview,
              review.oauth.resource == ZoomMCP.origin + "/" + ZoomMCP.path.joined(separator:"/"),
              review.oauth.issuer == "https://zoom.us", case .registered = review.oauth.client,
              review.oauth.authorize == "https://zoom.us/oauth/authorize",
              review.oauth.token == "https://zoom.us/oauth/token",
              review.search.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              review.update.wholeMatch(of: /[a-f0-9]{64}/) != nil, review.search != review.update else { return [] }
        return [review.oauth]
    }

    static func human(_ op: String, _ scopes: Set<String>, _ inputs: Set<String>, _ action: String = "read") -> ServiceRoute {
        ServiceRoute(profile:"zoom",operation:op,action:action,origin:"https://api.zoom.us",
                     endpoint:.official("https://api.zoom.us/v2"),methods:["oauth"],scopes:scopes.union(["identity"]),
                     callers:op == "next" ? ["widget"] : ["view"],inputs:inputs.union(["resource"]),uses:[.display])
    }

    static let row: Set<String> = ["id","host","topic","kind","minutes","zone","start","uuid","occurrence"]
    static let routes: [ServiceRoute] = [
        human("agenda",["list"],["range","cursor"]),
        human("next",["list"],[]),
        human("detail",["read"],["id","topic"]),
        human("join",["read"],["id","topic"]),
        human("summary",["summary"],["id","uuid"]),
        human("recordings",["recordings"],["id","uuid"]),
        human("transcript",["transcript"],["id","uuid"]),
        human("create",["read","create"],["topic","start","zone","minutes"],"create"),
        human("reschedule",["read","update"],row.union(["scope","move"]),"update"),
        human("cancel",["read","cancel"],row.union(["scope"]),"delete"),
        ServiceRoute(profile:"zoomagent",operation:"search",action:"read",origin:ZoomMCP.origin,
            endpoint:.official(ZoomMCP.origin),methods:["oauth"],scopes:["search"],callers:["agent"],
            inputs:["resource","term"],uses:[.display,.localModel]),
        ServiceRoute(profile:"zoomagent",operation:"shift",action:"update",origin:ZoomMCP.origin,
            endpoint:.official(ZoomMCP.origin),methods:["oauth"],scopes:["search","update"],callers:["agent"],
            inputs:row.union(["resource","move"]),uses:[.display,.localModel])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal(), route = session.route, request = session.request
        guard request.selector == "me", request.input["resource"] == .string("me"),
              account.entry == route.profile, account.declaration == route.profile, !account.expired,
              account.origin == route.origin, request.binding.entry == route.profile,
              account.method == "oauth", account.scopes.isSuperset(of:route.scopes),
              route.callers.contains(request.caller) else { throw ComponentAdapterError.denied }
        let owner = try ZoomOwner(account.subject)
        let run: @Sendable () async throws -> CJ = {
            if route.profile == "zoomagent" {
                guard request.localModel == true, let review = ZoomMCP.review, !reviewedMCP.isEmpty else {
                    throw ComponentAdapterError.unavailable
                }
                let client = ZoomMCP(owner:owner,input:request.input,searchPin:review.search,updatePin:review.update) {
                    try await session.remoteMCP(path:ZoomMCP.path,tool:$0,schemaDigest:$1,arguments:$2,readOnly:$3)
                }
                return try await client.execute(route.operation)
            }
            guard route.profile == "zoom", request.caller != "agent" else { throw ComponentAdapterError.denied }
            let api = ZoomAPI(owner:owner,input:request.input,now:.now) { command, path, query in
                try await ZoomGate.shared.check(account.subject)
                let reply = try await session.send(command,path:path,query:query,limit:524288)
                if reply.status == 429 || reply.status == 503 {
                    await ZoomGate.shared.pause(account.subject,seconds:reply.retryAfter ?? 60)
                }
                return reply
            }
            return try await api.execute(route.operation)
        }
        if route.action == "read" { return try await run() }
        return try await ZoomGate.shared.write(account.subject,run)
    }
}

private actor ZoomGate {
    static let shared = ZoomGate()
    private var active = Set<String>()
    private var paused = [String:ContinuousClock.Instant]()

    func check(_ subject: String) throws {
        paused = paused.filter { $0.value > .now }
        guard paused[subject] == nil else { throw ComponentAdapterError.limit }
    }

    func pause(_ subject: String, seconds: Int) {
        let until = ContinuousClock.now + .seconds(min(86400,max(1,seconds)))
        paused[subject] = max(paused[subject] ?? until,until)
    }

    func write(_ subject: String, _ perform: @Sendable () async throws -> CJ) async throws -> CJ {
        try check(subject)
        guard active.insert(subject).inserted else { throw ComponentAdapterError.conflict }
        defer { active.remove(subject) }
        return try await perform()
    }
}
