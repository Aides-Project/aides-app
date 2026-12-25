import AidesCore
import Foundation

extension OutlookMail {
    static let syncVersion = "graph-folders-v2"

    static func deltaQuery(_ items: [URLQueryItem], key: String) -> Bool {
        guard items.count == 1, items[0].name == key, let token = items[0].value,
              !token.isEmpty, token.utf8.count <= 4000, !token.contains("://"),
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { return false }
        return true
    }

    // Graph emits both slash and OData entity-key paths. Pin the resource
    // and exact case-sensitive ID, preserving provider encoding on the wire.
    func pageRoot(_ link: String, folder: String, delta: Bool) throws -> URL {
        let endpoint = try session.endpoint()
        let url = try endpoint.validate(link)
        let suffix = delta ? "/messages/delta" : "/messages"
        let valid = ["mailfolders","mailFolders"].contains { name in
            let prefix = "/v1.0/me/" + name
            return url.path(percentEncoded:false) == prefix + "/" + folder + suffix ||
                   url.path(percentEncoded:false) == prefix + "('" + folder + "')" + suffix
        }
        guard valid, let base = link.split(separator:"?",maxSplits:1).first else {
            throw ServiceTransportError.pagination
        }
        return try endpoint.validate(String(base))
    }

    func delta(folder: String, baseline: String?) async throws -> String {
        let path = ["me","mailFolders",folder,"messages","delta"]
        let root = try session.endpoint().url(segments:path)
        var seen = ServicePagination(initial:root,maxPages:48)
        var link = baseline.map { OutlookOAuth.origin + $0 }
        var restarting = false, continuing = false
        while true {
            let response: ServiceResponse
            if let link {
                try seen.advance(cursor:link)
                var pages = try ServicePagination(initial:pageRoot(link,folder:folder,delta:true))
                response = try await session.next(link,pages:&pages,headers:Self.prefer) {
                    Self.deltaQuery($0,key:continuing ? "$skiptoken" : "$deltatoken")
                }
            } else {
                response = try await session.send(.get,path:path,query:[
                    .init(name:"$select",value:"id,parentFolderId,isRead")],headers:Self.prefer)
            }
            if response.status == 410 || (response.status == 404 &&
                (try? ComponentJSONDocument.decode(response.body,path:"sync"))?["error"]?["code"] == .string("SyncStateNotFound")) {
                guard !restarting, link != nil else { throw ComponentAdapterError.conflict }
                restarting = true
                continuing = false
                link = nil
                seen = ServicePagination(initial:root,maxPages:48)
                continue
            }
            let page = try OutlookOAuth.json(response)
            guard let rows = page["value"]?.arrayValue, rows.count <= 2048,
                  (page["@odata.nextLink"] == nil) != (page["@odata.deltaLink"] == nil)
            else { throw ComponentAdapterError.invalid }
            // Duplicates, removals and out-of-order events are legal. Never
            // increment/decrement an unread counter based on event order.
            for row in rows {
                _ = try Self.remote(row)
                if let removed = row["@removed"] {
                    guard removed.objectValue != nil else { throw ComponentAdapterError.invalid }
                } else if let parent = row["parentFolderId"], parent != .string(folder) {
                    throw ComponentAdapterError.conflict
                }
            }
            if page["@odata.nextLink"] != nil {
                link = try page.field("@odata.nextLink")
                continuing = true
                continue
            }
            let raw = try page.field("@odata.deltaLink")
            _ = try pageRoot(raw,folder:folder,delta:true)
            let terminal = try session.endpoint().validate(raw)
            guard raw.hasPrefix(OutlookOAuth.origin + "/"),
                  let parts = URLComponents(url:terminal,resolvingAgainstBaseURL:false),
                  Self.deltaQuery(parts.queryItems ?? [],key:"$deltatoken"),
                  let query = parts.percentEncodedQuery, query.utf8.count <= 4096, !query.contains("://") else { throw ServiceTransportError.pagination }
            // Retain the exact relative target. Revalidate the folder on use.
            return String(raw.dropFirst(OutlookOAuth.origin.count))
        }
    }

    private func statistics(_ plan: MailStatistics, inbox: String) async throws -> [SyncChange] {
        let response = try await session.send(.get,path:["me","mailFolders",inbox,"messages"],query:[
            .init(name:"$select",value:"id,parentFolderId,flag,isRead,receivedDateTime"),
            .init(name:"$orderby",value:"receivedDateTime desc"), .init(name:"$top",value:"50")
        ],headers:Self.prefer)
        let page = try OutlookOAuth.json(response)
        let items = try Self.rows(page,max:50).map { row -> MailStatistics.Item in
            guard row["parentFolderId"] == .string(inbox), let read = row["isRead"]?.boolValue,
                  let status = row["flag"]?["flagStatus"]?.stringValue,
                  ["flagged","notFlagged","complete"].contains(status) else { throw ComponentAdapterError.conflict }
            return try .init(starred:status == "flagged",unread:!read,
                             received:MailStatistics.Item.timestamp(row.field("receivedDateTime")))
        }
        return try plan.changes(items,partial:page["@odata.nextLink"] != nil)
    }

    func refresh() async throws -> CJ {
        try await session.syncWithRows(queryVersion:Self.syncVersion,mode:.snapshot) { _, committed in
            var rows = [SyncChange]()
            for box in try await directory() {
                let id = try Self.remote(box)
                let key = try TaskBasis.fingerprint([scope,id,Self.syncVersion])
                let query = try await delta(folder:id,baseline:committed[key]?.stringValue)
                rows.append(.upsert(key,.string(query)))
            }
            let inbox = try await get(["mailFolders","inbox"],"id,unreadItemCount")
            let key = try TaskBasis.fingerprint([scope,Self.remote(inbox),Self.syncVersion])
            guard rows.contains(where:{ if case .upsert(let id,_) = $0 { return key == id }; return false }),
                  let count = inbox["unreadItemCount"]?.intValue, count >= 0 else { throw ComponentAdapterError.conflict }
            rows.append(.upsert("unread",.int(count)))
            if let plan = try await MailStatistics.plan(session) {
                rows += try await statistics(plan,inbox:Self.remote(inbox))
            }
            return .page(rows,next:nil,baseline:"folders")
        } project: { rows in
            guard let count = rows["unread"]?.intValue else { throw ComponentAdapterError.invalid }
            return .object(["status":.string("ok"),"updated":.string(ISO8601DateFormatter().string(from:.now)),
                            "unread":.int(count)])
        }
    }

    func snapshot() async throws -> CJ {
        guard let cached = try await session.cachedSync(operation:"refresh",input:.object([:]),queryVersion:Self.syncVersion),
              let count = cached.result["unread"]?.intValue, let updated = cached.result["updated"]?.stringValue
        else { return .object(["status":.string("empty")]) }
        return .object(["status":.string("ok"),"updated":.string(updated),"unread":.int(count),"stale":.bool(cached.stale)])
    }
}
