import AidesCore
import Foundation

/// A typed seam for deterministic DAV replays. The host path always uses the
/// authenticated DAVClient, never a component-provided transport or URL.
protocol CalDAVTransport: Sendable {
    func find(path: [String], depth: Int, collection: Bool) async throws -> [DAVRow]
    func report(path: [String], _ query: DAVRead) async throws -> [DAVRow]
    func calendarAddresses(path: [String]) async throws -> Set<String>
    func put(path: [String], data: Data, etag: String?) async throws -> ServiceResponse
}

struct CalDAVService: Sendable {
    let dav: any CalDAVTransport
    let path: [String]
    let binding: String
    let scopes: Set<String>
    let check: @Sendable () async throws -> Void
    var calendar: String { path.last ?? "" }

    struct Entry: Sendable {
        let row: DAVRow
        let document: CalDocument
        let item: CalOccurrence
        let id, version: String
        var scheduleTag: String? { row.properties["schedule-tag"] }
        var event: CalEvent { document.events[item.index] }

        func reviewedVersion(_ meeting: CalMeeting) throws -> String {
            try TaskBasis.fingerprint([version,meeting.identity ?? "",meeting.role,meeting.notify])
        }
    }

    func collection() async throws -> DAVRow {
        try await check()
        let rows = try await dav.find(path:path,depth:0,collection:true)
        guard rows.count == 1, let row = rows.first, row.canRead,
              row.properties["resourcetype"] == "calendar" else { throw ComponentAdapterError.denied }
        try row.requireReadable()
        return row
    }

    private func entries(_ window: GoogleInterval) async throws -> [Entry] {
        guard !window.start.contains("."), !window.end.contains(".") else { throw ComponentAdapterError.invalid }
        let report = DAVRead.calendar(start:CalStamp.universal(window.from),end:CalStamp.universal(window.until))
        let matches = try await dav.report(path:path,report)
        guard matches.count <= 256 else { throw ComponentAdapterError.limit }
        var versions = [Data:String]()
        for row in matches {
            try row.requireReadable()
            guard let tag = row.properties["getetag"], !tag.isEmpty,
                  versions.updateValue(tag,forKey:Data(row.name.utf8)) == nil else { throw ComponentAdapterError.invalid }
        }
        var items = [Entry]()
        var identifiers = Set<Data>()
        for start in stride(from:0,to:matches.count,by:25) {
            try await check()
            let names = matches[start...].prefix(25).map(\.name)
            let rows = try await dav.report(path:path,.multiget(names:names))
            for row in rows {
                try Task.checkCancellation()
                try row.requireReadable()
                guard let raw = row.properties["calendar-data"], let tag = row.properties["getetag"],
                      let expected = versions.removeValue(forKey:Data(row.name.utf8)),
                      tag.utf8.elementsEqual(expected.utf8) else { throw ComponentAdapterError.conflict }
                let document = try CalDocument(raw)
                guard identifiers.insert(Data(document.uid.utf8)).inserted else { throw ComponentAdapterError.conflict }
                let object = try TaskBasis.fingerprint([binding,calendar,row.name,document.uid])
                let version = try TaskBasis.fingerprint([object,tag,row.properties["schedule-tag"] ?? ""])
                for item in try document.occurrences(in:window) {
                    guard items.count < 256 else { throw ComponentAdapterError.limit }
                    let id = try TaskBasis.fingerprint([object,CalStamp.universal(item.original)])
                    items.append(Entry(row:row,document:document,item:item,id:id,version:version))
                }
            }
        }
        guard versions.isEmpty else { throw ComponentAdapterError.conflict }
        return items.sorted { $0.item.from == $1.item.from ? $0.id < $1.id : $0.item.from < $1.item.from }
    }

    func list(_ input: CJ, caller: String) async throws -> CJ {
        let agent = caller == "agent"
        let window = try GoogleInterval(input:input,allowDefault:!agent,query:true)
        guard let offset = input["offset"]?.intValue, (0...248).contains(offset), offset % 8 == 0
        else { throw ComponentAdapterError.invalid }
        let own = try await collection()
        let results = try await entries(window)
        let page = results.dropFirst(offset).prefix(8)
        let editable = caller == "view" && own.canUpdate
        let scheduled = editable && page.contains { $0.event.scheduled }
        let addresses = scheduled ? try await dav.calendarAddresses(path:path) : []
        let items = try page.map { entry -> CJ in
            let item = entry.item
            var row: [String:CJ] = [
                "source":.string("Nextcloud CalDAV"),"title":.string(entry.event.title),
                "start":.string(item.start),"end":.string(item.end),
                "zone":.string(item.zone),"allDay":.bool(item.span.start.day)
            ]
            guard !agent else { return .object(row) }
            let meeting = CalMeeting(entry.event,addresses:addresses,scheduleTag:entry.scheduleTag)
            let canEdit = editable && entry.row.etag != nil
            let organizer = canEdit && meeting.role == "organizer"
            row["resource"] = .string(calendar)
            row["id"] = .string(entry.id)
            row["version"] = .string(try entry.reviewedVersion(meeting))
            row["series"] = .bool(entry.document.events[entry.document.master].recurring)
            row["role"] = .string(meeting.role)
            row["guests"] = .int(meeting.guests)
            row["response"] = .string(meeting.response)
            row["notify"] = .string(meeting.notify)
            row["canMove"] = .bool(organizer && item.span.explicitEnd && scopes.contains("cal.move"))
            row["canCancel"] = .bool(organizer && scopes.contains("cal.cancel"))
            row["canReply"] = .bool(canEdit && meeting.role == "attendee" && scopes.contains("cal.reply"))
            return .object(row)
        }
        try await check()
        return .object(["items":.array(items),"next":.int(offset+8 < results.count ? offset+8 : -1)])
    }

    func write(_ operation: String, input: CJ, request: UUID, now: Date = .now) async throws -> CJ {
        guard ["create","move","cancel","reply"].contains(operation),
              scopes.contains("cal.read"), scopes.contains("cal." + operation) else { throw ComponentAdapterError.denied }
        let own = try await collection()
        let target: String, proposed: CalDocument, expected: String?
        if operation == "create" {
            guard own.canCreate else { throw ComponentAdapterError.denied }
            proposed = try CalDocument.create(input,uid:request,now:now)
            target = proposed.uid + ".ics"
            expected = nil
        } else {
            guard own.canUpdate else { throw ComponentAdapterError.denied }
            let start = try input.field("previousStart")
            let date = try GoogleInterval.instant(start)
            let formatter = ISO8601DateFormatter()
            let window = try GoogleInterval(formatter.string(from:date),formatter.string(from:date.addingTimeInterval(1)))
            let items = try await entries(window)
            guard let entry = items.first(where:{ input["id"] == .string($0.id) }),
                  let tag = entry.row.etag else {
                throw ComponentAdapterError.conflict
            }
            target = entry.row.name
            let addresses = entry.event.scheduled ? try await dav.calendarAddresses(path:path) : []
            let meeting = CalMeeting(entry.event,addresses:addresses,scheduleTag:entry.scheduleTag)
            guard input["version"] == .string(try entry.reviewedVersion(meeting)) else {
                throw ComponentAdapterError.conflict
            }
            proposed = try entry.document.changing(operation,input:input,item:entry.item,addresses:addresses,
                                                   scheduleTag:entry.scheduleTag,now:now)
            let rows = try await dav.find(path:path+[target],depth:0,collection:false)
            guard let row = rows.first, row.canRead && row.canUpdate else { throw ComponentAdapterError.denied }
            try row.requireReadable()
            guard let latest = row.etag else { throw ComponentAdapterError.conflict }
            let draft = SyncDraft(id:entry.id,baseVersion:tag,content:input)
            expected = try draft.compare(remote:.object(["id":.string(entry.id)]),version:latest).requireStrongETag()
        }

        try await check()
        let result = try await dav.put(path:path+[target],data:Data(proposed.text.utf8),etag:expected)
        if [409,412].contains(result.status) {
            // Reconcile once without dispatching another write. The gateway
            // leaves the editor's original draft intact for explicit review.
            _ = try? await dav.report(path:path,.multiget(names:[target]))
            throw ComponentAdapterError.conflict
        }
        try result.requireSuccess()
        guard [200,201,204].contains(result.status) else { throw ComponentAdapterError.unknown }
        let readback = try await dav.report(path:path,.multiget(names:[target]))
        guard let row = readback.first, row.etag != nil, row.etag != expected,
              let text = row.properties["calendar-data"] else { throw ComponentAdapterError.unknown }
        try row.requireReadable()
        let stored = try CalDocument(text)
        guard try proposed.matches(stored) else { throw ComponentAdapterError.unknown }
        try await check()
        return .object(["status":.string("verified"),"resource":.string(calendar)])
    }
}

extension CalDocument {
    /// Compare semantics of every occurrence, allowing only volatile provider
    /// stamps and per-recipient delivery metadata to vary. Never claim mail
    /// delivery, even when the resource itself was stored and read back.
    func matches(_ other: CalDocument) throws -> Bool {
        func signature(_ event: CalEvent) -> [String] {
            let content = event.lines.compactMap { line -> String? in
                if ["CREATED","DTSTAMP","LAST-MODIFIED"].contains(line.key) { return nil }
                if ["ATTENDEE","ORGANIZER"].contains(line.key) {
                    let params = line.fields.filter { !$0.uppercased().hasPrefix("SCHEDULE-STATUS=") }.sorted()
                    return ([line.key] + params).joined(separator:";") + ":" + line.value
                }
                return line.raw
            }
            return content.sorted() + event.alarms.map(\.raw)
        }
        func signatures(_ doc: Self) throws -> [String] {
            try doc.events.map { try TaskBasis.fingerprint(signature($0)) }.sorted()
        }
        guard uid.utf8.elementsEqual(other.uid.utf8), events.count == other.events.count else { return false }
        return try signatures(self) == signatures(other)
    }
}
