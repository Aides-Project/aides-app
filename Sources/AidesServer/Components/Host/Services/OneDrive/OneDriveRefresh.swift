import AidesCore
import Foundation

extension OneDrive {
    /// Graph delta for business drives may require a drive-root traversal.
    /// Never upgrade this folder grant to that scope. A bounded replacement
    /// snapshot uses the folder content tag when available, otherwise scans
    /// the explicitly selected directory only. No page URLs enter storage.
    func refresh() async throws -> CJ {
        try await session.sync(queryVersion:"onedrive-folder-v1") { cursor in
            let folder = try await resolve("")
            if let tag = folder.contentTag, cursor.baseline == tag {
                let response = try await session.send(.get,path:path + [root,"children"],query:Self.metadata,
                                                      headers:["If-None-Match":tag])
                if response.status == 304 {
                    guard try await item(root).contentTag == tag else { throw ComponentAdapterError.conflict }
                    return .unchanged
                }
                _ = try checked(response)
            }
            let children = try await list(folder)
            let rows = children.rows.sorted {
                if $0.modified != $1.modified { return $0.modified > $1.modified }
                return $0.id < $1.id
            }.prefix(10)
            var changes = rows.map { SyncChange.upsert($0.id,$0.row("")) }
            changes.append(.upsert("$version",.string(folder.version)))
            changes.append(.upsert("$partial",.bool(children.partial)))
            return .page(changes,next:nil,baseline:children.partial ? nil : folder.contentTag)
        } project: { saved in
            guard let version = saved["$version"]?.stringValue, let partial = saved["$partial"]?.boolValue else {
                throw ComponentAdapterError.invalid
            }
            let rows = saved.values.filter { $0.objectValue != nil }.sorted {
                if $0["modified"] != $1["modified"] { return ($0["modified"]?.text ?? "") > ($1["modified"]?.text ?? "") }
                return ($0["id"]?.text ?? "") < ($1["id"]?.text ?? "")
            }
            return result(rows,version:version,status:partial ? "partial" : nil)
        }
    }
}
