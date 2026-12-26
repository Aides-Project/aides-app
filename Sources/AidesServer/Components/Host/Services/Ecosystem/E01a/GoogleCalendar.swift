import AidesCore
import Foundation

enum EcoE01a: ServiceAdapter {
    static let origin = "https://www.googleapis.com"
    static let routes: [ServiceRoute] = {
        var output = [ServiceRoute]()
        let span: Set<String> = ["start","end"]
        let current: Set<String> = ["id","version","scope","title","previousStart","previousEnd","guests","notify"]
        for agent in [false,true] {
            func add(_ op:String, _ action:String, _ scopes:Set<String>, _ inputs:Set<String>) {
                var callers: Set<String> = agent ? ["agent"] : ["view"]
                var uses: Set<DataPurpose> = agent ? [.display,.localModel] : [.display]
                if !agent && op == "events" { callers.insert("widget") }
                if op == "refresh" { callers = ["automation"]; uses = [.display,.storage,.automation] }
                let selected = op != "calendars"
                output.append(ServiceRoute(profile:agent ? "googlecalendaragent" : "googlecalendar",
                    operation:op,action:action,origin:agent ? "https://calendarmcp.googleapis.com" : origin,
                    endpoint:agent ? .specialized : .official(origin + "/calendar/v3"),methods:["oauth"],
                    scopes:scopes,callers:callers,inputs:selected ? inputs.union(["resource"]) : inputs,
                    requiresResource:selected,uses:uses))
            }
            add("events","read",["read"],span.union(agent ? ["offset"] : ["offset","master"]))
            add("detail","read",["read"],["id"])
            add("create","create",["read","write"],span.union(["title"]))
            add("move","update",["read","write"],current.union(span))
            add("reply","update",["read","write"],current.union(["response"]))
            if agent {
                add("suggest","read",["busy"],span)
            } else {
                add("calendars","read",["calendars"],["offset"])
                add("busy","read",["busy"],span)
                add("open","read",["read"],["id"])
                add("cancel","delete",["read","write"],current)
                add("refresh","refresh",["read"],[])
                add("cached","read",["read"],["offset"])
            }
        }
        return output
    }()

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        let route = session.route
        let account = try session.principal()
        guard account.entry == route.profile, account.declaration == route.profile,
              account.method == "oauth", account.installation.uuidString == request.binding.component,
              !account.expired, account.endpoint == nil, !account.privateNetwork,
              request.profile == route.profile, request.binding.entry == route.profile,
              let grant = request.purposeGrant, grant.expiresAt > .now, grant.allowed.isSuperset(of:route.uses),
              request.operation["connection"] == .string(route.profile)
        else { throw ComponentAdapterError.denied }
        if let selector = request.selector {
            guard request.settings["resources"]?.strings.contains(selector) == true else {
                throw ComponentAdapterError.denied
            }
        }
        let binding = try TaskBasis.fingerprint([account.workspace.uuidString,account.installation.uuidString,
            account.id.uuidString,account.generation.uuidString,account.subject,request.binding.id.uuidString,
            request.binding.generation?.uuidString ?? "",String(request.binding.version),route.profile])
        let service = try GoogleCalendarService(selector:request.selector,input:request.input,
            agent:route.profile == "googlecalendaragent",operation:route.operation,
            binding:binding,canWrite:account.scopes.contains("write"),
            send:{ command,path,query,headers in
                let result = try await session.send(command,path:path,query:query,headers:headers)
                if [400,401,403,404,429].contains(result.status) {
                    switch command {
                    case .post,.patch,.delete: session.rejectSpecializedMutation()
                    default: break
                    }
                }
                return result
            },
            tool:{ try await session.workspaceMCP(tool:$0,arguments:$1) })
        if route.operation == "refresh" || route.operation == "cached" {
            return try await service.synchronize(session)
        }
        if ["create","update","delete"].contains(route.action) {
            let lock = try TaskBasis.fingerprint([account.workspace.uuidString,service.resource.lowercased()])
            return try await GoogleCalendarGate.shared.perform(lock) { try await service.run() }
        }
        let result = try await service.run()
        return try CalendarWidgetInterval.project(result, caller: request.caller, operation: request.operation)
    }
}

/// Shared by paired clients and human/MCP connections. Reject a parallel
/// approval instead of queueing a second write with stale guest information.
actor GoogleCalendarGate {
    static let shared = GoogleCalendarGate()
    private var pending = Set<String>()

    func perform(_ key:String, _ action:@Sendable () async throws -> CJ) async throws -> CJ {
        guard pending.insert(key).inserted else { throw ComponentAdapterError.conflict }
        defer { pending.remove(key) }
        return try await action()
    }
}

/// Both transports are trusted host closures. They are never interchangeable:
/// an MCP refusal, missing schema, or a read-back error ends the operation.
struct GoogleCalendarService: Sendable {
    typealias Send = @Sendable (ServiceCommand,[String],[URLQueryItem],[String:String]) async throws -> ServiceResponse
    typealias Tool = @Sendable (String,[String:CJ]) async throws -> CJ
    let resource, operation, binding: String
    let canWrite: Bool
    let agent: Bool
    let input: CJ
    let send: Send
    let tool: Tool
    let offset: Int
    static let size = 8
    var path: [String] { ["calendars",resource,"events"] }
    var calendar: CJ { .string(resource) }

    static func valid(_ id:String) -> Bool {
        id.utf8.count <= 256 && id.wholeMatch(of:/[a-zA-Z0-9._+#'-]+@[a-zA-Z0-9._-]+/) != nil
    }
    init(selector:String?, input:CJ, agent:Bool, operation:String, binding:String = "", canWrite:Bool = true,
         send:@escaping Send, tool:@escaping Tool) throws {
        guard let offset = (input["offset"] ?? .int(0)).intValue, (0...(operation == "cached" ? 2040 : 248)).contains(offset),
              offset % Self.size == 0 else { throw ComponentAdapterError.invalid }
        self.offset = offset
        self.binding = binding
        self.canWrite = canWrite
        if operation == "calendars" {
            guard !agent, selector == nil, input["resource"] == nil else { throw ComponentAdapterError.denied }
            resource = ""
        } else {
            guard let selector, Self.valid(selector), input["resource"] == nil || input["resource"] == .string(selector)
            else { throw ComponentAdapterError.denied }
            resource = selector
        }
        self.input = input
        self.agent = agent
        self.operation = operation
        self.send = send
        self.tool = tool
    }
    static func decode(_ response:ServiceResponse) throws -> CJ {
        try response.requireSuccess()
        guard response.status == 200 || response.status == 201,
              let json = try? JSONDecoder().decode(CJ.self,from:response.body),
              json.objectValue != nil, json["error"] == nil else { throw ComponentAdapterError.invalid }
        return json
    }

    func run() async throws -> CJ {
        switch operation {
        case "calendars": return try await list(nil)
        case "events":
            if let master = input["master"]?.stringValue, !master.isEmpty {
                guard !agent, offset == 0 else { throw ComponentAdapterError.denied }
                let event = try await get(GoogleCalendarEvent.identifier(master))
                guard event.master else { throw ComponentAdapterError.invalid }
                return Self.slice([event.row],offset:0)
            }
            return try await list(GoogleInterval(input:input,allowDefault:!agent,query:true))
        case "open" where !agent:
            let id = try GoogleCalendarEvent.identifier(input["id"]?.stringValue)
            let raw = try Self.decode(await send(.get,path+[id],[],[:]))
            return try Self.link(raw,id:id,resource:resource)
        case "detail": return try await get(GoogleCalendarEvent.identifier(input["id"]?.stringValue)).row
        case "busy" where !agent, "suggest" where agent:
            return try await availability(GoogleInterval(input:input,allowDefault:!agent,query:true))
        case "create","move","reply","cancel": return try await change()
        default: throw ComponentAdapterError.denied
        }
    }

    static func link(_ raw:CJ, id:String, resource:String) throws -> CJ {
        let eid = Data((id + " " + resource).utf8).base64EncodedString()
            .replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_")
            .replacingOccurrences(of:"=",with:"")
        guard raw["id"] == .string(id), raw["status"] != .string("cancelled"),
              let link = raw["htmlLink"]?.stringValue,
              ["https://www.google.com/calendar/event?eid=" + eid,
               "https://calendar.google.com/calendar/event?eid=" + eid].contains(link)
        else { throw ComponentAdapterError.denied }
        return .object(["id":.string(id),"link":.string(link)])
    }

    func get(_ id:String) async throws -> GoogleCalendarEvent {
        let raw: CJ
        if agent {
            raw = try await tool("get_event",["calendarId":calendar,"eventId":.string(id)])
        } else {
            raw = try Self.decode(await send(.get,path+[id],[],[:]))
        }
        guard raw["id"] == .string(id) else { throw ComponentAdapterError.conflict }
        return try GoogleCalendarEvent(raw,resource:resource,agent:agent,binding:binding,editable:canWrite)
    }

    static func token(_ value:CJ?) throws -> String? {
        guard let value else { return nil }
        guard let token = value.stringValue, (1...4096).contains(token.utf8.count),
              !token.contains("://"),token.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw ComponentAdapterError.invalid }
        return token
    }

    func list(_ span: GoogleInterval?) async throws -> CJ {
        var page: String?
        var seen = Set<String>(), ids = Set<String>(), rows = [CJ]()
        for _ in 0..<32 {
            let raw:CJ
            if agent {
                guard let span else { throw ComponentAdapterError.denied }
                var args:[String:CJ] = ["calendarId":calendar,"pageSize":.int(Self.size),
                    "startTime":.string(span.minimum),"endTime":.string(span.maximum),"orderBy":.string("startTime")]
                if let page { args["pageToken"] = .string(page) }
                raw = try await tool("list_events",args)
            } else {
                var query = [URLQueryItem(name:"maxResults",value:String(Self.size))]
                if let span {
                    query += [.init(name:"timeMin",value:span.minimum),.init(name:"timeMax",value:span.maximum),
                              .init(name:"singleEvents",value:"true"),.init(name:"orderBy",value:"startTime")]
                }
                if let page { query.append(.init(name:"pageToken",value:page)) }
                let target = span == nil ? ["users","me","calendarList"] : path
                raw = try Self.decode(await send(.get,target,query,[:]))
            }
            guard let items = raw[agent ? "events" : "items"]?.arrayValue, items.count <= Self.size
            else { throw ComponentAdapterError.invalid }
            for item in items {
                guard let id = item["id"]?.stringValue, ids.insert(id).inserted else { throw ComponentAdapterError.conflict }
                if span == nil {
                    guard Self.valid(id),let name = item["summary"]?.stringValue,
                          let access = item["accessRole"]?.stringValue else { throw ComponentAdapterError.invalid }
                    rows.append(.object(["resource":.string(id),"title":.string(String(name.prefix(256))),
                                         "role":.string(access),"primary":.bool(item["primary"] == .bool(true))]))
                } else if item["status"] != .string("cancelled") {
                    let editable = ["writer","owner"].contains(raw["accessRole"]?.stringValue ?? "")
                    rows.append(try GoogleCalendarEvent(item,resource:resource,agent:agent,binding:binding,editable:canWrite && editable).row)
                }
            }
            page = try Self.token(raw["nextPageToken"])
            if let page, !seen.insert(page).inserted { throw ComponentAdapterError.invalid }
            if page == nil || rows.count >= offset + Self.size {
                if offset == 248 && (page != nil || rows.count > 256) { throw ComponentAdapterError.limit }
                return Self.slice(rows,offset:offset,more:page != nil)
            }
        }
        throw ComponentAdapterError.limit
    }

    static func slice(_ rows:[CJ], offset:Int, more:Bool = false) -> CJ {
        let next = more || rows.count > offset + size ? offset + size : -1
        return .object(["items":.array(Array(rows.dropFirst(offset).prefix(size))),"next":.int(next)])
    }

    func availability(_ span: GoogleInterval) async throws -> CJ {
        let raw:[CJ]
        if agent {
            let response = try await tool("suggest_time",["attendeeEmails":.array([calendar]),
                "startTime":.string(span.minimum),"endTime":.string(span.maximum),"durationMinutes":.int(30)])
            guard (response["omittedAttendees"] ?? .array([])).arrayValue?.isEmpty == true,
                  let slots = response["timeSlots"]?.arrayValue else { throw ComponentAdapterError.unavailable }
            raw = slots
        } else {
            let body = CJ.object(["timeMin":.string(span.minimum),"timeMax":.string(span.maximum),
                "calendarExpansionMax":.int(1),"items":.array([.object(["id":calendar])])])
            let response = try Self.decode(await send(.query(body),["freeBusy"],[],[:]))
            guard let result = response["calendars"]?[resource],result["errors"] == nil,
                  let slots = result["busy"]?.arrayValue else { throw ComponentAdapterError.unavailable }
            raw = slots
        }
        guard raw.count <= 200 else { throw ComponentAdapterError.limit }
        let rows:[CJ] = try raw.map { item in
            let slot = try agent ? GoogleInterval(event:item) : GoogleInterval(input:item,allowDefault:false,query:true)
            guard !slot.day, slot.from >= span.from, slot.until <= span.until else { throw ComponentAdapterError.invalid }
            return .object(["start":.string(slot.start),"end":.string(slot.end)])
        }
        return .object(["items":.array(rows),"kind":.string(agent ? "suggested" : "busy")])
    }
}
