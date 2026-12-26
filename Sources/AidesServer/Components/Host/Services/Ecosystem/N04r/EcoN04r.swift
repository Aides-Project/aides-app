import AidesCore
import Foundation

enum EcoN04r: ServiceAdapter {
    static let origin = "https://readwise.io"
    static let queryVersion = "reader-library-1"

    static func route(_ name: String, _ action: String, _ keys: Set<String>,
                      callers: Set<String> = ["view"], uses: Set<DataPurpose> = [.display]) -> ServiceRoute {
        let write = action == "create" || action == "update"
        return ServiceRoute(profile:"reader", operation:name, action:action, origin:origin,
                            endpoint:.official(origin + "/api/v3"), methods:["token"],
                            scopes:write ? ["documents.read","documents.write"] : ["documents.read"],
                            callers:callers, inputs:keys, uses:uses)
    }

    static let routes = [
        route("documents","read",["id","tag","location","updatedAfter","pageCursor"],
              callers:["view","agent"],uses:[.display,.localModel]),
        route("readersave","create",["url"]),
        route("readermove","update",["id","version","location"]),
        route("readerretag","update",["id","version","tags"]),
        route("readerrefresh","refresh",[],callers:["automation"],uses:[.display,.storage,.automation]),
        route("readerstatus","read",[])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal()
        let request = session.request, input = request.input, operation = session.route.operation
        guard account.declaration == "reader", account.entry == "reader", account.origin == origin,
              account.method == "token", account.endpoint == nil, !account.privateNetwork,
              request.binding.entry == "reader", request.selector == "library",
              request.settings["resources"] == .array([.string("library")]),
              let fields = input.objectValue, fields.values.allSatisfy({ $0.stringValue != nil }),
              session.route.inputs.isSuperset(of:fields.keys) else { throw ComponentAdapterError.denied }
        if operation == "readerstatus" {
            guard let snapshot = try await session.cachedSync(operation:"readerrefresh", input:.object([:]),
                                                              queryVersion:queryVersion),
                  let count = snapshot.result["count"]?.intValue else { return .object(["stale":.bool(true)]) }
            let time = Date(timeIntervalSince1970:Double(snapshot.lastRefresh))
            return .object(["count":.int(count), "stale":.bool(snapshot.stale),
                            "asOf":.string(time.ISO8601Format())])
        }
        let client = ReaderClient(generation:account.generation) { command,path,query in
            let response = try await session.send(command,path:path,query:query,trailingSlash:true)
            // Only a definitive rejection of this mutation clears uncertainty.
            // A failed subsequent GET must never authorize another write.
            if [400,401,402,403,404,429].contains(response.status) {
                switch command {
                case .post, .patch: session.rejectSpecializedMutation()
                default: break
                }
            }
            return response
        }
        switch operation {
        case "documents": return try await client.documents(input)
        case "readerrefresh":
            return try await session.sync(queryVersion:queryVersion,mode:.delta) { cursor in
                try await client.refresh(cursor)
            } project: { rows in .object(["count":.int(rows.count)]) }
        case "readersave", "readermove", "readerretag":
            return try await ReaderGate.shared.write(client,operation:operation,input:input)
        default: throw ComponentAdapterError.denied
        }
    }
}

extension ReaderClient {
    /// Reader has no deletion feed. Expire the incremental baseline daily to
    /// reconcile removals by complete scan. Only IDs and revisions survive.
    /// Carry the first request time across pages and restart with an overlap
    /// so updates in the same second or while reading a page are not skipped.
    func refresh(_ cursor: ServiceSyncCursor, now: Int = Int(Date.now.timeIntervalSince1970)) async throws -> ServiceSyncPage {
        let previous = cursor.baseline?.split(separator:":") ?? []
        var query = [String:CJ]()
        var full = now, start = now, seen = 0
        if cursor.baseline != nil {
            guard previous.count == 2, let rebuilt = Int(previous[0]), let since = Int(previous[1]),
                  rebuilt > 0, rebuilt <= since, since <= now, now - rebuilt < 86400 else { return .expired }
            full = rebuilt
            query["updatedAfter"] = .string(Date(timeIntervalSince1970:Double(since - 2)).ISO8601Format())
        }
        if let next = cursor.next {
            let parts = next.split(separator:":")
            guard parts.count == 3, let began = Int(parts[0]), began > 0, began <= now,
                  let processed = Int(parts[1]), (1...3200).contains(processed),
                  ReaderPage.validCursor(String(parts[2])) else { return .expired }
            start = began
            seen = processed
            if cursor.baseline == nil { full = start }
            query["pageCursor"] = .string(String(parts[2]))
        }
        let page: ReaderPage
        do { page = try await list(.object(query),limit:100) }
        catch ComponentAdapterError.invalid where cursor.next != nil { return .expired }
        // A truncated scan cannot establish removals. Refuse to publish a
        // round whose returned rows cannot account for the reported total.
        seen += page.skipped + page.documents.count
        guard page.next == nil ? seen == page.total : seen < page.total else { throw ComponentAdapterError.conflict }
        let changes: [SyncChange] = page.documents.map { .upsert($0.id, .object(["version":.string($0.updated)])) }
        if let next = page.next { return .page(changes,next:"\(start):\(seen):\(next)",baseline:nil) }
        return .page(changes,next:nil,baseline:"\(full):\(start)")
    }
}
