import AidesCore
import Foundation

extension GoogleCalendarService {
    static let syncVersion = "calendar-masters-v1"

    // A fixed query per selected calendar. Filtering or expanding recurring
    // series by the visible week would be incompatible with syncToken.
    func delta(_ cursor: ServiceSyncCursor) async throws -> ServiceSyncPage {
        guard !agent, operation == "refresh" else { throw ComponentAdapterError.denied }
        var query = [URLQueryItem(name:"maxResults",value:"100"),.init(name:"singleEvents",value:"false"),
                     .init(name:"showDeleted",value:"true")]
        if let token = cursor.baseline { query.append(.init(name:"syncToken",value:token)) }
        if let page = cursor.next { query.append(.init(name:"pageToken",value:page)) }
        let response = try await send(.get,path,query,[:])
        if response.status == 410 && (cursor.baseline != nil || cursor.next != nil) { return .expired }
        if [429,503].contains(response.status) { throw SyncFailure.rateLimited(seconds:response.retryAfter ?? 60) }
        let raw = try Self.decode(response)
        let next = try Self.token(raw["nextPageToken"])
        let watermark = try Self.token(raw["nextSyncToken"])
        guard (next == nil) != (watermark == nil), let items = raw["items"]?.arrayValue, items.count <= 100
        else { throw ComponentAdapterError.invalid }
        let changes:[SyncChange] = try items.map { record in
            let id = try GoogleCalendarEvent.identifier(record["id"]?.stringValue)
            if record["status"] == .string("cancelled") { return .delete(id) }
            let event = try GoogleCalendarEvent(record,resource:resource,agent:false,binding:binding,editable:false)
            return .upsert(id,.object(["id":.string(id),"version":.string(event.version),"title":.string(event.title),
                "start":.string(event.time.start),"end":.string(event.time.end),"master":.bool(event.master)]))
        }
        return .page(changes,next:next,baseline:watermark)
    }

    func synchronize(_ session:ServiceSession) async throws -> CJ {
        if operation == "refresh" {
            return try await session.sync(queryVersion:Self.syncVersion,mode:.delta) { cursor in
                try await delta(cursor)
            } project: { rows in .object(["count":.int(rows.count)]) }
        }
        let match:CJ = input["resource"] == nil ? .object([:]) : .object(["resource":calendar])
        let snapshot = try await session.cachedSync(operation:"refresh",input:match,queryVersion:Self.syncVersion) { _,rows in
            let events = rows.values.sorted { a,b in
                (a["start"]?.stringValue ?? "",a["id"]?.stringValue ?? "") <
                (b["start"]?.stringValue ?? "",b["id"]?.stringValue ?? "")
            }
            return Self.slice(events,offset:offset)
        }
        var result = snapshot?.result.objectValue ?? ["items":.array([]),"next":.int(-1)]
        result["lastRefresh"] = .int(snapshot?.lastRefresh ?? 0)
        result["stale"] = .bool(snapshot?.stale ?? true)
        return .object(result)
    }
}
