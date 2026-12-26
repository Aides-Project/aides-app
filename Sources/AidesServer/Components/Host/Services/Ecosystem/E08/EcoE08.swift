import AidesCore
import Foundation

enum EcoE08: ServiceAdapter {
    static let origin = "https://api.track.toggl.com"
    private static let draft: Set<String> = ["entry","title","tags","start","stop"]

    private static func route(_ operation: String, _ action: String = "read", _ inputs: Set<String> = []) -> ServiceRoute {
        .init(profile:"toggl", operation:operation, action:action, origin:origin,
              endpoint:.official(origin + "/api/v9"), methods:["token"],
              scopes:action == "read" ? ["entries.read"] : ["entries.read","entries.write"],
              callers:operation == "summary" ? ["view","agent"] : ["view"], inputs:inputs,
              uses:operation == "summary" ? [.display,.localModel] : operation == "compare" ? [.display,.storage] : [.display])
    }

    static let routes: [ServiceRoute] = [
        route("current"), route("open"), route("history","read",["from","until"]),
        route("summary","read",["from","until"]), route("compare","read",["from","until"]),
        route("review","read",draft.union(["mode"])), route("start","create",["pin","title","tags"]),
        route("manual","create",["pin","title","tags","start","stop"]),
        route("stop","update",["pin","entry","version"]), route("edit","update",draft.union(["pin","version"]))
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal(), request = session.request, route = session.route
        guard let selector = request.selector, request.settings["resources"] == .array([.string(selector)]),
              account.origin == origin, account.entry == "toggl", account.declaration == "toggl",
              request.binding.entry == "toggl", account.method == "token", account.scopes.isSuperset(of:route.scopes),
              route.callers.contains(request.caller), request.input.objectValue?.values.allSatisfy({ $0.stringValue != nil }) == true
        else { throw ComponentAdapterError.denied }
        let scope = try TogglScope(subject:account.subject, selector:selector)
        let gate = TogglGuard.shared
        let api = TogglTrack(scope:scope) { command, path, query in
            try await gate.check(user:scope.user)
            let response = try await session.send(command, path:path, query:query, limit:path == ["me"] ? 128 << 10 : 2 << 20)
            if [400,401,402,403,404,409,412,422,429].contains(response.status) {
                switch command {
                case .patch, .post, .replace: session.rejectSpecializedMutation()
                default: break
                }
            }
            if [402,429,503].contains(response.status) {
                await gate.wait(user:scope.user, seconds:response.retryAfter ?? (response.status == 402 ? 3600 : 60))
            }
            return response
        }
        let name = try await api.verify(writing:route.action == "create")
        let operation = route.operation
        switch operation {
        case "current": return try await api.current(name:name)
        case "open": return .object(["id":.string(selector),"link":.string("https://track.toggl.com/timer")])
        case "history","summary","compare": return try await api.report(operation, input:request.input, name:name)
        default:
            let authority = try TaskBasis.fingerprint(request.binding) + account.generation.uuidString
            if operation == "review" {
                guard let mode = request.input["mode"]?.stringValue else { throw ComponentAdapterError.invalid }
                return try await api.change(mode, input:request.input, name:name, authority:authority, preview:true)
            }
            return try await gate.perform(user:scope.user) {
                try await api.change(operation, input:request.input, name:name, authority:authority, preview:false)
            }
        }
    }
}

extension EcoE08 {
    /// Keep the ephemeral review pin off human-readable approval surfaces.
    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = routes.first(where: { request.operation["id"] == .string($0.operation) })
        else { throw ComponentAdapterError.denied }
        if route.action == "read" { return nil }
        let session = try await route.authorize(request, transport:.init())
        let account = try session.principal()
        let scope = try TogglScope(subject:account.subject, selector:request.selector ?? "")
        let proposal = try TogglChange(mode:route.operation, input:request.input, now:.now)
        let effect: String = switch route.operation {
        case "start": "Start now / 立即开始"
        case "manual": "Add a closed entry / 补录一条工时"
        case "stop": "Stop now / 立即停止"
        default: "Edit one entry / 修改一条记录"
        }
        var lines = [scope.account + " · " + account.name.debugDescription, effect + " · " + proposal.entry]
        if let v = request.input["version"]?.stringValue { lines.append("Version / 版本 " + v.debugDescription) }
        if !proposal.title.isEmpty { lines.append("Description / 说明 " + proposal.title.debugDescription) }
        if let tags = proposal.tags { lines.append("Tags / 全部标签 " + tags.debugDescription) }
        if let begin = proposal.start, let end = proposal.stop {
            lines.append(begin.ISO8601Format() + " → " + end.ISO8601Format())
        }
        lines.append("One personal entry. Workspace visibility applies. / 仅本人一条记录，遵循工作区可见范围。")
        return lines.joined(separator:"\n")
    }
}
