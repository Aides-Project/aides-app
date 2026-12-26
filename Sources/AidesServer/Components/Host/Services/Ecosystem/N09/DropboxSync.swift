import AidesCore
import Foundation

extension DropboxAPI {
    /// A DeletedMetadata entry has no file ID. Apply changes in cursor order
    /// keyed by the provider's canonical lower path, including move-out and
    /// same-path replacement. Retain the actual Dropbox ID and version in rows.
    func deltas(_ page: DropboxPage, parent: DropboxItem) throws -> [SyncChange] {
        try page.entries.map { entry in
            let path = try DropboxItem.childPath(entry.field("path_lower"),of:parent.lower)
            let key = ComponentAdapterHost.digest(Data(path.utf8))
            if entry[".tag"] == .string("deleted") || DropboxItem.excluded(entry) {
                return .delete(key)
            }
            let item = try DropboxItem(entry,scope:scope,parent:parent)
            guard !item.directory else { return .delete(key) }
            return .upsert(key,item.row(""))
        }
    }

    func delta(_ cursor: ServiceSyncCursor, parent: DropboxItem) async throws -> ServiceSyncPage {
        let token = cursor.next ?? cursor.baseline
        let response: DropboxPage
        do {
            response = try await page(parent,cursor:token,delta:true)
        } catch DropboxIssue.reset where token != nil { return .expired }
        guard !response.more || response.cursor != token else { throw ComponentAdapterError.conflict }
        let changes = try deltas(response,parent:parent)
        guard try await item(root.folder) == parent else { throw ComponentAdapterError.conflict }
        return .page(changes,next:response.more ? response.cursor : nil,baseline:response.more ? nil : response.cursor)
    }

    static func recent(_ rows:[CJ]) throws -> [CJ] {
        var seen = Set<String>()
        for row in rows {
            guard seen.insert(try row.field("id")).inserted else { throw ComponentAdapterError.conflict }
        }
        return Array(rows.sorted { a,b in
            if a["modified"] != b["modified"] { return (a["modified"]?.text ?? "") > (b["modified"]?.text ?? "") }
            return (a["id"]?.text ?? "") < (b["id"]?.text ?? "")
        }.prefix(10))
    }
}
