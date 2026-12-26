import AidesCore
import Foundation

extension WebDAVClient {
    func nextcloudSnapshot(_ files: NextcloudFiles) async throws -> CJ {
        let version = "nextcloud-recent-v1"
        guard input == .object([:]) else { throw ComponentAdapterError.denied }
        if session.route.operation == "snapshot" {
            guard let cached = try await session.cachedSync(operation: "refresh", input: input, queryVersion: version),
                  var projection = cached.result.objectValue else {
                var fields = result("unavailable")
                fields["stale"] = .bool(true)
                fields["asOf"] = .string("")
                return .object(fields)
            }
            projection["stale"] = .bool(cached.stale)
            return .object(projection)
        }
        return try await files.dav.sync(path: files.root.parts, queryVersion: version) { row in
            let item = ServiceDAVItem(url: row.url, status: row.status, properties: row.properties, failures: row.failures)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            let entry = try WebDAVEntry(item, path: WebDAVPath(row.name), formatter: formatter, iso: ISO8601DateFormatter())
            guard !entry.partial, !entry.etag.isEmpty else { throw ComponentAdapterError.conflict }
            return entry.row
        } project: { items in
            let recent = NextcloudFiles.recent(items)
            let status = recent.isEmpty ? "empty" : items.values.contains { $0["modified"] == .string("") } ? "partial" : "ok"
            return .object(result(status, rows: recent))
        }
    }
}

extension NextcloudFiles {
    static func recent(_ rows: [String:CJ]) -> [CJ] {
        rows.keys.sorted {
            let a = rows[$0]?["modified"]?.stringValue ?? ""
            let b = rows[$1]?["modified"]?.stringValue ?? ""
            return a == b ? $0 < $1 : a > b
        }.prefix(8).compactMap { rows[$0] }
    }
}
