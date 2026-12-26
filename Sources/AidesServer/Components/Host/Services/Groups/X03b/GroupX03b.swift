import AidesCore
import Foundation

extension DAVClient: CalDAVTransport {}

enum GroupX03b: ServiceAdapter {
    static let routes: [ServiceRoute] = {
        let target: Set<String> = ["id","version","title","scope","guests","notify","previousStart","previousEnd"]
        func route(_ operation: String, action: String = "read", fields: Set<String>,
                   callers: Set<String> = ["view"], uses: Set<DataPurpose> = [.display]) -> ServiceRoute {
            var scopes: Set<String> = ["cal.read"]
            if operation != "events" {
                let scope = ["agenda":"agent","refresh":"sync"][operation] ?? operation
                scopes.insert("cal." + scope)
            }
            return ServiceRoute(profile:"caldav",operation:operation,action:action,origin:"https://caldav.invalid",
                endpoint:.bound,methods:["appPassword"],scopes:scopes,callers:callers,
                inputs:fields.union(["resource"]),uses:uses)
        }
        return [
            route("events",fields:["start","end","offset"],callers:["view","widget"]),
            route("agenda",fields:["start","end","offset"],callers:["agent"],uses:[.display,.localModel]),
            route("create",action:"create",fields:["title","start","end"]),
            route("move",action:"update",fields:target.union(["start","end"])),
            route("cancel",action:"update",fields:target),
            route("reply",action:"update",fields:target.union(["response"])),
            route("refresh",action:"refresh",fields:[],callers:["automation"],uses:[.display,.storage,.automation])
        ]
    }()

    // An account may be shared by multiple bindings. Only advertise an
    // operation when this binding selected it and all its grants still exist.
    static func bindingScopes(account: Set<String>, operations: [String]) -> Set<String> {
        Set(routes.filter { operations.contains($0.operation) && $0.scopes.isSubset(of:account) }.flatMap(\.scopes))
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        let route = session.route
        let account = try session.principal()
        try session.requireSelectedPurposes()
        guard request.profile == "caldav", request.operation["connection"] == .string("caldav"),
              account.entry == "caldav", account.declaration == "caldav", account.method == "appPassword",
              account.installation.uuidString == request.binding.component, request.binding.entry == "caldav",
              !account.expired, account.endpoint != nil, request.caller != "agent" || request.localModel == true,
              let operations = request.settings["operations"]?.strings, operations.contains(route.operation),
              let selector = request.selector, let resources = request.settings["resources"]?.strings,
              resources.count == 1, resources[0].utf8.elementsEqual(selector.utf8),
              request.input["resource"] == nil || request.input["resource"]?.stringValue?.utf8.elementsEqual(selector.utf8) == true
        else { throw ComponentAdapterError.denied }
        let dav = try DAVClient(session)
        let path = dav.scope.home + [selector]
        try dav.scope.check(path,collection:true)
        let identity = try TaskBasis.fingerprint([account.workspace.uuidString,account.installation.uuidString,
            account.id.uuidString,account.generation.uuidString,account.subject,account.endpoint ?? "",
            request.binding.id.uuidString,request.binding.generation?.uuidString ?? "",String(request.binding.version)])
        let scopes = bindingScopes(account:account.scopes,operations:operations)
        let service = CalDAVService(dav:dav,path:path,binding:identity,scopes:scopes,
                                    check:{ try await session.check() })
        switch route.operation {
        case "events","agenda":
            let result = try await service.list(request.input,caller:request.caller)
            return try CalendarWidgetInterval.project(result,caller:request.caller,operation:request.operation)
        case "refresh":
            return try await dav.sync(path:path,queryVersion:"caldav-v1") { row in
                guard let tag = row.etag else { throw ComponentAdapterError.invalid }
                return .object(["etag":.string(tag)])
            } project: { .object(["count":.int($0.count)]) }
        case "create","move","cancel","reply":
            let key = try TaskBasis.fingerprint([account.workspace.uuidString,account.endpoint ?? "",account.subject,selector])
            return try await GoogleCalendarGate.shared.perform(key) {
                try await service.write(route.operation,input:request.input,request:request.id)
            }
        default: throw ComponentAdapterError.denied
        }
    }
}
