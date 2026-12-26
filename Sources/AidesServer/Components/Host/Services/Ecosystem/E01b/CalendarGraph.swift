import AidesCore
import Foundation

struct OutlookCalendarGraph: Sendable {
    static let origin = "https://graph.microsoft.com"
    static let base = origin + "/v1.0"
    static let fields = "id,changeKey,subject,start,end,originalStartTimeZone,isAllDay,isOrganizer,isCancelled,type,seriesMasterId,attendees,responseStatus,showAs"
    static let calendarFields = "id,name,isDefaultCalendar,canEdit"
    static let headers = ["Prefer":#"outlook.timezone="UTC", odata.maxpagesize=50"#]
    let resource: String
    let binding: String
    let subject: String
    let write: Bool
    let send: @Sendable (ServiceCommand,[String],[URLQueryItem],String?) async throws -> ServiceResponse

    var root: [String] { ["me","calendars",resource] }

    static func select(_ value: String) -> URLQueryItem { .init(name:"$select",value:value) }

    func calendar() async throws -> CJ {
        let result = try OutlookOAuth.json(await send(.get,root,[Self.select(Self.calendarFields)],nil))
        guard result["id"] == .string(resource), result["isDefaultCalendar"]?.boolValue != nil,
              result["canEdit"]?.boolValue != nil, result["name"]?.stringValue != nil else {
            throw ComponentAdapterError.denied
        }
        return result
    }

    func fetch(_ id: String, writable: Bool, allowMissing: Bool = false) async throws -> OutlookEvent? {
        let path = try root + ["events", OutlookEvent.key(id)]
        let response = try await send(.get,path,[Self.select(Self.fields)],nil)
        if allowMissing && response.status == 404,
           let err = try? ComponentJSONDocument.decode(response.body,path:"graph"),
           err["error"]?["code"] == .string("ErrorItemNotFound") { return nil }
        let result = try OutlookOAuth.json(response)
        guard result["id"] == .string(id) else { throw ComponentAdapterError.conflict }
        return try OutlookEvent(result,resource:resource,writable:writable,binding:binding)
    }

    /// Keep provider query encoding untouched. Store only the checked relative
    /// target, revalidating its exact tenant subject, path and window on use.
    func cursor(_ value: String, path: [String], query: [URLQueryItem], terminal: Bool = false) throws -> String {
        let bad = ServiceTransportError.pagination
        let endpoint = try ServiceEndpoint(official:Self.base)
        guard value.hasPrefix(Self.base + "/"), value.utf8.count <= 4096,
              let parts = URLComponents(url:try endpoint.validate(value),resolvingAgainstBaseURL:false),
              let items = parts.queryItems, !items.isEmpty,
              Set(items.map { $0.name.lowercased() }).count == items.count else { throw bad }
        let root = "/v1.0/"
        let owner = ["me","users/" + subject,"users('" + subject + "')"]
        let delta = path.last == "delta"
        let paths: [String]
        if delta { paths = ["calendarView/delta","calendarview/delta"] }
        else if path.count == 2 { paths = ["calendars"] }
        else { paths = ["calendarView","calendarview"].flatMap { (view: String) -> [String] in
            ["calendars/" + resource + "/" + view, "calendars('" + resource + "')/" + view]
        } }
        guard owner.contains(where:{ prefix in paths.contains(where:{ parts.path == root + prefix + "/" + $0 }) })
        else { throw bad }
        let key = terminal ? "$deltatoken" : "$skiptoken"
        var hasToken = false
        for field in items {
            guard let raw = field.value, !raw.isEmpty, !raw.contains("://"),
                  !raw.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) else { throw bad }
            switch field.name.lowercased() {
            case key: guard !hasToken else { throw bad }; hasToken = true
            case "$skip" where !delta:
                guard !hasToken, let skip = Int(raw), (1...2048).contains(skip) else { throw bad }
                hasToken = true
            case "$top" where !delta:
                guard let count = Int(raw), (1...100).contains(count) else { throw bad }
            default:
                guard !delta, query.contains(where:{
                    $0.name.lowercased() == field.name.lowercased() && $0.value == raw
                }) else { throw bad }
            }
        }
        guard hasToken else { throw bad }
        return String(value.dropFirst(Self.origin.count))
    }

    func page(_ path: [String], query: [URLQueryItem], next: String?, baseline: String? = nil) async throws -> ServiceResponse {
        if let suffix = next ?? baseline {
            let link = Self.origin + suffix
            _ = try cursor(link,path:path,query:query,terminal:next == nil)
            return try await send(.get,path,[],link)
        }
        return try await send(.get,path,query,nil)
    }

    func list(_ path: [String], query: [URLQueryItem]) async throws -> [CJ] {
        var result = [CJ](), seen = Set<String>(), ids = Set<String>()
        var next: String?
        repeat {
            let reply = try OutlookOAuth.json(await page(path,query:query,next:next))
            guard let records = reply["value"]?.arrayValue, reply["@odata.deltaLink"] == nil,
                  result.count + records.count <= 2048 else { throw ComponentAdapterError.invalid }
            for record in records {
                guard try ids.insert(OutlookEvent.key(record.field("id"))).inserted else { throw ComponentAdapterError.conflict }
                result.append(record)
            }
            if let link = reply["@odata.nextLink"] {
                guard let value = link.stringValue, seen.count < 31, seen.insert(value).inserted else {
                    throw ServiceTransportError.pagination
                }
                next = try cursor(value,path:path,query:query)
            } else { next = nil }
        } while next != nil
        return result
    }

    func calendars(offset: Int) async throws -> CJ {
        let rows = try await list(["me","calendars"],query:[Self.select(Self.calendarFields)])
        let items = try rows.map { row -> CJ in
            guard let name = row["name"]?.stringValue, name.utf8.count <= 1024,
                  let primary = row["isDefaultCalendar"]?.boolValue, let edit = row["canEdit"]?.boolValue
            else { throw ComponentAdapterError.invalid }
            return .object(["id":.string(try row.field("id")),"name":.string(name),
                            "primary":.bool(primary),"writable":.bool(edit && write)])
        }
        return try batch(items,offset:offset)
    }

    func batch(_ items: [CJ], offset: Int) throws -> CJ {
        guard (0...items.count).contains(offset) else { throw ComponentAdapterError.conflict }
        let rows = Array(items.dropFirst(offset).prefix(20))
        let next = offset + rows.count
        return .object(["resource":.string(resource),"items":.array(rows),"next":.int(next < items.count ? next : -1)])
    }

    func events(_ range: OutlookInterval, offset: Int, masters: Bool, busy: Bool) async throws -> CJ {
        let cal = try await calendar()
        let editable = cal["canEdit"] == .bool(true) && write
        let rows = try await list(root + ["calendarView"],query:range.query + [Self.select(Self.fields)])
        let items = try rows.map { try OutlookEvent($0,resource:resource,writable:editable,binding:binding) }
            .filter { $0.overlaps(range) && $0.row["scope"] == .string("single") }
            .sorted { ($0.interval.start,$0.id) < ($1.interval.start,$1.id) }
        if masters {
            var seen = Set<String>(), ids = [String]()
            for item in items {
                if let id = item.row["series"]?.stringValue, !id.isEmpty, seen.insert(id).inserted { ids.append(id) }
            }
            guard (0...ids.count).contains(offset) else { throw ComponentAdapterError.conflict }
            var series = [CJ]()
            for id in ids.dropFirst(offset).prefix(8) {
                guard let item = try await fetch(id,writable:editable), !item.cancelled, item.row["scope"] == .string("series")
                else { throw ComponentAdapterError.conflict }
                series.append(item.row)
            }
            let next = offset + series.count
            return .object(["resource":.string(resource),"items":.array(series),"next":.int(next < ids.count ? next : -1)])
        }
        if busy {
            let slots = items.compactMap { item -> CJ? in
                guard let value = item.row["availability"], value != .string("free") else { return nil }
                return .object(["start":.string(item.interval.first),"end":.string(item.interval.last),"availability":value])
            }
            let result = try batch(slots,offset:offset)
            var fields = result.objectValue ?? [:]
            fields["summary"] = .array([.object(["next":result["next"] ?? .int(-1)])])
            return .object(fields)
        }
        return try batch(items.map(\.row),offset:offset)
    }

    func syncPage(range: OutlookInterval, cursor token: ServiceSyncCursor, primary: Bool) async throws -> ServiceSyncPage {
        let path = primary ? ["me","calendarView","delta"] : root + ["calendarView"]
        let query = range.query + (primary ? [] : [Self.select(Self.fields)])
        if primary {
            let current = try OutlookOAuth.json(await send(.get,["me","calendar"],[Self.select("id")],nil))
            guard current["id"] == .string(resource) else { throw ComponentAdapterError.conflict }
        }
        let reply = try await page(path,query:query,next:token.next,baseline:token.baseline)
        if reply.status == 410 { return .expired }
        if reply.status == 404,
           (try? ComponentJSONDocument.decode(reply.body,path:"sync"))?["error"]?["code"] == .string("SyncStateNotFound") {
            return .expired
        }
        let page = try OutlookOAuth.json(reply)
        guard let records = page["value"]?.arrayValue, records.count <= 2048,
              primary ? (page["@odata.nextLink"] == nil) != (page["@odata.deltaLink"] == nil) : page["@odata.deltaLink"] == nil
        else { throw ComponentAdapterError.invalid }
        let changes = try records.map { item -> SyncChange in
            let id = try OutlookEvent.key(item.field("id"))
            if let removal = item["@removed"] {
                guard primary && removal["reason"] == .string("deleted") else { throw ComponentAdapterError.invalid }
                return .delete(id)
            }
            if item["isCancelled"] == .bool(true) { return .delete(id) }
            let event = try OutlookEvent(item,resource:resource,writable:false,binding:binding)
            guard event.overlaps(range), event.row["scope"] == .string("single") else { return .delete(id) }
            var data = [String:CJ]()
            for key in ["title","start","end","source","version","availability"] { data[key] = event.row[key] }
            return .upsert(id,.object(data))
        }
        let next = try page["@odata.nextLink"].map { _ in try cursor(page.field("@odata.nextLink"),path:path,query:query) }
        let baseline = try page["@odata.deltaLink"].map { _ in try cursor(page.field("@odata.deltaLink"),path:path,query:query,terminal:true) }
        return .page(changes,next:next,baseline:baseline)
    }
}
