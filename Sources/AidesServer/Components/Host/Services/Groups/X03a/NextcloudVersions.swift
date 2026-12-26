import AidesCore
import Foundation

extension WebDAVClient {
    func versions() async throws -> CJ {
        guard let nextcloud, session.request.caller == "view", session.route.scopes.contains("dav.versions")
        else { throw ComponentAdapterError.denied }
        let tag = try expectedTag()
        try await checkParents(of: path)
        let fileID = try await nextcloud.selected(path, etag: tag)
        let folder = ["remote.php", "dav", "versions", nextcloud.dav.scope.uid, "versions", fileID]
        let rows = try await nextcloud.dav.find(path: folder, depth: 1)
        // Check again after listing. A concurrent move, replacement, permission
        // loss or missing file invalidates even a successful history response.
        guard try await nextcloud.selected(path, etag: tag) == fileID else { throw ComponentAdapterError.conflict }
        let items = try NextcloudFiles.history(rows, folder: folder)
        let status = items.count > 50 ? "partial" : items.isEmpty ? "empty" : "ok"
        return .object(result(status, rows: Array(items.prefix(50))))
    }
}

extension NextcloudFiles {
    static func history(_ rows: [DAVRow], folder: [String]) throws -> [CJ] {
        guard let own = rows.first(where: { $0.path == folder }), own.properties["resourcetype"] == "collection"
        else { throw ComponentAdapterError.invalid }
        try own.requireReadable()
        var versions = [(UInt64, CJ)]()
        for row in rows {
            guard row.path.starts(with: folder, by: { $0.utf8.elementsEqual($1.utf8) }),
                  row.properties["current-user-privilege-set"] == nil || row.canRead else {
                throw ComponentAdapterError.denied
            }
            if row.path.count == folder.count { continue }
            try row.requireReadable()
            guard row.path.count == folder.count + 1, row.properties["resourcetype"] == "",
                  let timestamp = UInt64(row.name), String(timestamp) == row.name,
                  timestamp > 0, timestamp <= 253402300799 else { throw ComponentAdapterError.invalid }
            let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
            let size = row.properties["getcontentlength"].flatMap(Int.init).flatMap { $0 >= 0 ? $0 : nil } ?? -1
            versions.append((timestamp, .object([
                "name": .string(row.name), "path": .string(""), "kind": .string("file"), "size": .int(size),
                "modified": .string(ISO8601DateFormatter().string(from: date)),
                "etag": .string(""), "code": .int(200), "detail": .string("")
            ])))
        }
        return versions.sorted { $0.0 > $1.0 }.map(\.1)
    }
}
