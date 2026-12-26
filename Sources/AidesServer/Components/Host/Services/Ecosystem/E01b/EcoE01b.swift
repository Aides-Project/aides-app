import AidesCore
import Foundation

enum EcoE01b: ServiceAdapter {
    static let profile = "outlookcalendar"
    private static let queryVersion = "graph-calendar-window-v1"
    private static let selected: Set<String> = ["id","version","title","guests","scope","previousStart","previousEnd"]
    private static func route(_ operation: String, _ keys: Set<String>, action: String = "read") -> ServiceRoute {
        let scoped = operation != "calendars"
        let refresh = action == "refresh"
        return .init(profile:profile,operation:operation,action:action,origin:OutlookCalendarGraph.origin,
                     endpoint:.official(OutlookCalendarGraph.base),methods:["oauth"],
                     scopes:action == "read" || refresh ? ["read"] : ["read","write"],
                     callers:refresh ? ["automation"] : operation == "events" ? ["view","widget"] : ["view"],
                     inputs:scoped ? keys.union(["resource"]) : keys,requiresResource:scoped,
                     uses:refresh ? [.display,.automation,.storage] : [.display])
    }
    static let routes = [
        route("calendars",["offset"]),route("events",["start","end","offset","masters"]),
        route("busy",["start","end","offset"]),route("detail",["id","version"]),route("open",["id","version"]),
        route("refresh",["start","end"],action:"refresh"),route("cached",["start","end","offset"]),
        route("create",["title","start","end"],action:"create"),
        route("move",selected.union(["start","end"]),action:"update"),
        route("cancel",selected,action:"delete"),route("reply",selected.union(["response"]),action:"update")
    ]

    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = routes.first(where:{ request.operation["id"] == .string($0.operation) }) else {
            throw ComponentAdapterError.denied
        }
        guard route.action != "read" && route.action != "refresh" else { return nil }
        let session = try await route.authorize(request,transport:.init())
        let graph = try client(session)
        let name = try session.principal().name.debugDescription
        return try "Outlook Calendar · " + name + " · " + graph.resource + "\n" +
            OutlookCalendarGraph.review(route.operation,request.input)
    }

    static func client(_ session: ServiceSession) throws -> OutlookCalendarGraph {
        let request = session.request, account = try session.principal(), route = session.route
        let selector = request.selector
        guard account.method == "oauth", account.origin == OutlookCalendarGraph.origin,
              account.entry == profile, account.declaration == profile, account.endpoint == nil,
              !account.privateNetwork, !account.expired, account.installation.uuidString == request.binding.component,
              request.binding.entry == profile, route.profile == profile, request.profile == profile,
              request.operation["connection"] == .string(profile), request.localModel == nil, request.mailBasis == nil,
              request.conditional == nil || route.action == "refresh",
              let grant = request.purposeGrant, grant.expiresAt > .now, grant.allowed.isSuperset(of:route.uses),
              try session.endpoint().url().absoluteString == OutlookCalendarGraph.base,
              account.scopes.isSubset(of:["read","write"]), route.scopes.isSubset(of:account.scopes),
              account.subject.wholeMatch(of:/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}:[A-Za-z0-9-]{1,128}/) != nil,
              let subject = account.subject.split(separator:":").last
        else { throw ComponentAdapterError.denied }
        let resource: String
        if route.requiresResource {
            guard let selector, request.settings["resources"] == .array([.string(selector)]),
                  request.input["resource"] == .string(selector) ||
                    (request.input["resource"] == nil && ["events","busy","refresh","cached"].contains(route.operation))
            else { throw ComponentAdapterError.denied }
            resource = try OutlookEvent.key(selector)
        } else {
            guard selector == nil, route.operation == "calendars" else { throw ComponentAdapterError.denied }
            resource = ""
        }
        let key = try TaskBasis.fingerprint([account.workspace.uuidString,account.installation.uuidString,
            account.id.uuidString,account.generation.uuidString,account.subject,request.binding.id.uuidString,
            request.binding.generation?.uuidString ?? "",String(request.binding.version),resource])
        return .init(resource:resource,binding:key,subject:String(subject),write:account.scopes.contains("write")) {
            command,path,query,link in
            try await OutlookCalendarGate.shared.check(account.subject)
            let headers = OutlookCalendarGraph.headers
            let response: ServiceResponse
            if let link {
                guard case .get = command, let base = link.split(separator:"?",maxSplits:1).first else {
                    throw ServiceTransportError.pagination
                }
                var pages = try ServicePagination(initial:session.endpoint().validate(String(base)))
                // cursor() has already checked the entire original target.
                response = try await session.next(link,pages:&pages,headers:headers) { !$0.isEmpty }
            } else {
                response = try await session.send(command,path:path,query:query,headers:headers)
            }
            if [429,503].contains(response.status) {
                await OutlookCalendarGate.shared.throttle(account.subject,seconds:response.retryAfter ?? 60)
            }
            if [400,401,403,404,429].contains(response.status) {
                switch command {
                case .post,.patch,.delete: session.rejectSpecializedMutation()
                default: break
                }
            }
            return response
        }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let api = try client(session), input = session.request.input, op = session.route.operation
        guard let offset = (input["offset"] ?? .int(0)).intValue, (0...2048).contains(offset) else {
            throw ComponentAdapterError.invalid
        }
        switch op {
        case "calendars": return try await api.calendars(offset:offset)
        case "events","busy":
            guard let masters = (input["masters"] ?? .bool(false)).boolValue,
                  !masters || session.request.caller == "view" else { throw ComponentAdapterError.denied }
            let result = try await api.events(OutlookInterval(input,allowWeek:true),offset:offset,masters:masters,busy:op == "busy")
            return try CalendarWidgetInterval.project(result, caller: session.request.caller, operation: session.request.operation)
        case "detail","open":
            let writable = try await api.calendar()["canEdit"] == .bool(true) && api.write
            let id = try OutlookEvent.key(input.field("id"))
            guard let item = try await api.fetch(id,writable:writable), !item.cancelled,
                  item.row["version"] == input["version"] else { throw ComponentAdapterError.conflict }
            if op == "open" {
                let response = try await api.send(.get,api.root + ["events",id],
                    [OutlookCalendarGraph.select("id,webLink,changeKey,type,seriesMasterId")],nil)
                let data = try OutlookOAuth.json(response)
                let version = try TaskBasis.fingerprint([api.binding,api.resource,id,data.field("changeKey"),
                                                         data.field("type"),item.row["series"]?.text ?? ""])
                guard data["id"] == .string(id), item.row["version"] == .string(version) else {
                    throw ComponentAdapterError.conflict
                }
                return try link(id:id,raw:data.field("webLink"),subject:session.principal().subject)
            }
            return item.row
        case "refresh":
            let window = try OutlookInterval(input,allowWeek:false)
            let primary = try await api.calendar()["isDefaultCalendar"] == .bool(true)
            return try await session.sync(queryVersion:queryVersion,mode:primary ? .delta:.snapshot) { cursor in
                try await api.syncPage(range:window,cursor:cursor,primary:primary)
            } project: { rows in
                .object(["count":.int(rows.count),"mode":.string(primary ? "delta":"snapshot")])
            }
        case "cached":
            _ = try OutlookInterval(input,allowWeek:false)
            var fields: [String:CJ] = ["start":.string(try input.field("start")),"end":.string(try input.field("end"))]
            for resource: CJ? in [.string(api.resource),nil] {
                fields["resource"] = resource
                if let cached = try await session.cachedSyncWithGrant(operation:"refresh",input:.object(fields),
                    queryVersion:queryVersion,project:{ _,rows,_ in
                        let ordered = rows.sorted { ($0.value["start"]?.text ?? "",$0.key) < ($1.value["start"]?.text ?? "",$1.key) }
                        return try api.batch(ordered.map(\.value),offset:offset)
                    }) {
                    var result = cached.result.objectValue ?? [:]
                    result["lastRefresh"] = .string(Date(timeIntervalSince1970:Double(cached.lastRefresh)).ISO8601Format())
                    result["status"] = .string(cached.stale ? "stale":"cached")
                    result["summary"] = .array([.object(result.filter { ["status","lastRefresh","next"].contains($0.key) })])
                    return .object(result)
                }
            }
            let summary: CJ = .object(["status":.string("noSnapshot"),"lastRefresh":.string(""),"next":.int(-1)])
            return .object(["summary":.array([summary]),"items":.array([]),"status":.string("noSnapshot"),"lastRefresh":.string(""),
                            "resource":.string(api.resource),"next":.int(-1)])
        case "create","move","cancel","reply":
            let subject = try session.principal().subject
            return try await OutlookCalendarGate.shared.edit(subject,calendar:api.resource) {
                try await api.change(op,input,invocation:session.request.id)
            }
        default: throw ComponentAdapterError.denied
        }
    }

    static func link(id: String, raw: String, subject: String) throws -> CJ {
        guard id.utf8.count <= 512, id.wholeMatch(of:/[A-Za-z0-9_-]+={0,2}/) != nil else {
            throw ComponentAdapterError.denied
        }
        let encoded = id.replacingOccurrences(of:"=",with:"%3D")
        let consumer = subject.hasPrefix("9188040d-6c67-4c5b-b112-36a304b66dad:")
        let root = consumer ? "https://outlook.live.com" : "https://outlook.office365.com"
        if raw == root + "/owa/?itemid=" + encoded + "&exvsurl=1&path=/calendar/item" {
            return .object(["id":.string(id),"link":.string(root + "/calendar/item/" + encoded)])
        }
        throw ComponentAdapterError.denied
    }
}

/// A second paired client must not pass the same preflight concurrently
/// and send duplicate notices. Serialize across connections to one mailbox.
actor OutlookCalendarGate {
    static let shared = OutlookCalendarGate()
    private var busy = Set<String>()
    private var retry = [String:Date]()

    func edit(_ subject: String, calendar: String, perform: @Sendable () async throws -> CJ) async throws -> CJ {
        let key = subject + "/" + calendar
        guard busy.insert(key).inserted else { throw ComponentAdapterError.conflict }
        defer { busy.remove(key) }
        return try await perform()
    }

    func check(_ subject: String, now: Date = .now) throws {
        guard (retry[subject] ?? .distantPast) <= now else { throw ComponentAdapterError.unavailable }
        retry[subject] = nil
    }

    func throttle(_ subject: String, seconds: Int, now: Date = .now) {
        retry = retry.filter { $0.value > now }
        let until = now.addingTimeInterval(Double(max(1,seconds)))
        retry[subject] = max(retry[subject] ?? .distantPast,until)
    }
}
