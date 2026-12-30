import AidesCore
import Foundation

enum EcoN01: ServiceAdapter {
    static let origin = "https://homeassistant.invalid"
    static let routes: [ServiceRoute] = [
        .init(profile:"homeassistant",operation:"devices",action:"read",origin:origin,endpoint:.bound,
              methods:["oauth"],scopes:["assist.read"],callers:["view","agent","widget"],
              inputs:["resource"],uses:[.display,.localModel]),
        .init(profile:"homeassistant",operation:"light",action:"update",origin:origin,endpoint:.bound,
              methods:["oauth"],scopes:["assist.read","assist.light"],callers:["view","agent"],
              inputs:["resource","id","version","command","brightness"],uses:[.display,.localModel]),
        .init(profile:"homeassistant",operation:"scene",action:"update",origin:origin,endpoint:.bound,
              methods:["oauth"],scopes:["assist.read","assist.light","assist.scene"],callers:["view"],
              inputs:["resource","id","version","target","percent"],uses:[.display]),
        .init(profile:"homehistory",operation:"history",action:"read",origin:"https://homehistory.invalid",endpoint:.bound,
              methods:["token"],scopes:["history.read"],callers:["view"],
              inputs:["resource","hours"],uses:[.display])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, route = session.route
        let account = try session.principal()
        guard account.entry == route.profile, account.declaration == route.profile,
              account.origin == route.origin, account.endpoint != nil, !account.expired,
              route.scopes.isSubset(of:account.scopes), route.methods.contains(account.method),
              let selected = request.selector, request.settings["resources"]?.arrayValue?.contains(.string(selected)) == true,
              request.input["resource"] == nil || request.input["resource"] == .string(selected)
        else { throw ComponentAdapterError.denied }
        try await session.check()
        if route.profile == "homehistory" {
            guard route.operation == "history", request.caller == "view",
                  let hours = request.input["hours"]?.stringValue else { throw ComponentAdapterError.denied }
            let feed = HomeHistory(sensor:selected,instance:account.name) { path,query in
                let response: ServiceResponse
                do { response = try await session.send(.get,path:path,query:query,limit:1_048_576) }
                catch ServiceTransportError.limit { throw ComponentAdapterError.limit }
                if response.status == 404 { return (404,.null) }
                if response.status == 413 { throw ComponentAdapterError.limit }
                try response.requireSuccess()
                return (response.status,try HomeHistory.decode(response.body))
            }
            return try await feed.trend(hours:hours)
        }
        let enabled = Set(request.settings["operations"]?.strings ?? [])
        guard route.profile == "homeassistant", account.method == "oauth",
              HomeAssist.enabled(route.operation, in: enabled),
              request.caller != "agent" || request.localModel == true else { throw ComponentAdapterError.denied }
        let lease = try TaskBasis.fingerprint([account.id.uuidString,account.generation.uuidString,
            account.workspace.uuidString,account.installation.uuidString,account.endpoint ?? "",
            try TaskBasis.fingerprint(request.binding),
            try TaskBasis.fingerprint(request.settings)])
        let controls = Set(routes.filter {
            request.caller == "view" && $0.profile == route.profile && $0.action == "update" &&
            $0.scopes.isSubset(of:account.scopes) &&
            HomeAssist.enabled($0.operation, in: enabled)
        }.map(\.operation))
        let generation = await request.store.snapshot().installed?[request.binding.component]?.generation
        let room = try HomeLightReview.room(selected, binding: request.binding, settings: request.settings,
                                            account: account, installation: generation)
        let api = HomeAssist(room:room,resource:selected,instance:account.name,
                                 lease:lease,controls:controls) { tool,args in
            let response = try await session.remoteMCP(path:["api","mcp","assist"],tool:tool.rawValue,
                                                       schemaDigest:tool.pin,arguments:args,readOnly:tool == .live)
            return try HomeTool.payload(response)
        }
        return try await api.perform(operation:route.operation,input:request.input)
    }
}
