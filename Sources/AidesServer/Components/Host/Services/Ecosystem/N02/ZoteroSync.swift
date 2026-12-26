import AidesCore
import Foundation

extension ZoteroAPI {
    static let queryVersion = "zotero-v1"

    /// Only top-level bibliography is cached. Trashed items and permanent
    /// deletions are separate signals. All pages must share a library version.
    func delta(_ cursor: ServiceSyncCursor) async throws -> ServiceSyncPage {
        guard let baseline = Int(cursor.baseline ?? "0"), baseline >= 0 else { throw ComponentAdapterError.invalid }
        var window = try ServiceOffsetWindow(limit:100, maxPages:32)
        var expected: Int?
        if let next = cursor.next {
            let parts = next.components(separatedBy:":")
            // Pre-upgrade drafts lack a total. Discard just the unfinished
            // scan via the host conflict path and keep the last committed token.
            guard parts.count == 3, let version = Int(parts[0]), version >= baseline,
                  let start = Int(parts[1]), let total = Int(parts[2]) else { throw ComponentAdapterError.conflict }
            expected = version
            window = try ServiceOffsetWindow(limit:100, maxPages:32, resuming:start, total:total)
        }
        let page = try await page(["items","top"],
            query:["itemType":Self.books,"since":String(baseline),"includeTrashed":"1","sort":"dateModified",
                   "direction":"asc"], start:window.offset,limit:window.limit)
        guard let total = page.providerTotal, page.version >= baseline, expected == nil || page.version == expected else {
            throw ComponentAdapterError.conflict
        }
        if page.version == baseline && cursor.baseline != nil && cursor.next == nil {
            guard page.rows.isEmpty else { throw ComponentAdapterError.invalid }
            return .unchanged
        }
        var changes = try page.rows.map { row -> SyncChange in
            let item = try library.validate(row)
            let id = try ZoteroLibrary.key(item["key"]?.stringValue)
            guard let revision = item["version"]?.intValue, revision <= page.version
            else { throw ComponentAdapterError.invalid }
            let deleted = item["deleted"] == .int(1) || item["deleted"] == .bool(true)
            let data = deleted ? nil : try library.metadata(item)
            return .versioned(id,data,revision:revision)
        }
        if try window.advance(count:page.rows.count, total:total, nextOffset:page.next) {
            return .page(changes,next:"\(page.version):\(window.offset):\(total)",baseline:nil)
        }
        if baseline > 0 {
            let response = try await request(library.path + ["deleted"],query:["since":String(baseline)])
            guard response.headers["last-modified-version"] == String(page.version) else {
                throw ComponentAdapterError.conflict
            }
            guard let deleted = try Self.decode(response)["items"]?.arrayValue else {
                throw ComponentAdapterError.invalid
            }
            for value in deleted {
                let id = try ZoteroLibrary.key(value.stringValue)
                changes.append(.versioned(id,nil,revision:page.version))
            }
        }
        return .page(changes,next:nil,baseline:String(page.version))
    }

    func cached(_ session: ServiceSession) async throws -> CJ {
        // No key verification call or remote fallback on the offline path.
        let term = try value("query")
        let selection: CJ = .object(["resource":.string(library.resource)])
        let snapshot = try await session.searchCachedSync(operation:"refresh",input:selection,
            queryVersion:Self.queryVersion,query:term,limit:20) { row in
                ["title","creators","doi","tags"].compactMap { row[$0]?.stringValue }.joined(separator:" ")
            } project: { .array($0) }
        guard let snapshot else { return result([],status:"unavailable") }
        let date = Date(timeIntervalSince1970:Double(snapshot.lastRefresh)).ISO8601Format()
        return result(snapshot.result.list,status:snapshot.stale ? "stale" : nil,asOf:date)
    }
}
