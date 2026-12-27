import AidesCore
import Foundation

/// Never expose a Dropbox path, change cursor, sharing info, or preview URL
/// as an action argument. The path is needed inside this adapter for writes.
struct DropboxItem: Sendable, Equatable {
    let id, name, lower, display, version, modified: String
    let rev, hash: String?
    let size: Int
    let downloadable: Bool
    let locked: Bool
    var directory: Bool { rev == nil }

    static func leaf(_ name: String) throws -> String {
        guard ResolvedLocationItem.leaf(name), !name.hasSuffix("."),
              name == name.trimmingCharacters(in:.whitespacesAndNewlines)
        else { throw ComponentAdapterError.invalid }
        return name
    }

    static func childPath(_ raw: String, of parent: String?) throws -> String {
        let parts = raw.components(separatedBy:"/")
        guard raw.utf8.count <= 4096, parts.count >= 2, parts.first == "",
              parts.dropFirst().allSatisfy({ (try? leaf($0)) != nil }),
              parent == nil || parts.dropLast().joined(separator:"/").utf8.elementsEqual(parent!.utf8)
        else { throw ComponentAdapterError.denied }
        return raw
    }

    static func excluded(_ row: CJ) -> Bool {
        row["sharing_info"] != nil || row["shared_folder_id"] != nil ||
        row["parent_shared_folder_id"] != nil || row["symlink_info"] != nil ||
        row["has_explicit_shared_members"] == .bool(true) || row["is_external"] == .bool(true)
    }

    init(_ row: CJ, scope: String, parent: Self? = nil, tag: String? = nil) throws {
        guard let type = row[".tag"]?.stringValue ?? tag, type == "file" || type == "folder",
              tag == nil || type == tag, let key = row["id"]?.stringValue,
              DropboxRoot.validID(key), key != parent?.id, !Self.excluded(row)
        else { throw ComponentAdapterError.denied }
        id = key
        name = try Self.leaf(row.field("name"))
        lower = try Self.childPath(row.field("path_lower"),of:parent?.lower)
        display = try Self.childPath(row.field("path_display"),of:nil)
        guard display.components(separatedBy:"/").last?.utf8.elementsEqual(name.utf8) == true,
              display.caseInsensitiveCompare(lower) == .orderedSame
        else { throw ComponentAdapterError.invalid }
        locked = row["file_lock_info"] != nil
        if type == "file" {
            let stamp = try row.field("rev")
            guard stamp.wholeMatch(of:/[0-9a-f]{9,128}/) != nil,
                  let count = row["size"]?.intValue, count >= 0,
                  let time = row["server_modified"]?.stringValue, (try? Date(time,strategy:.iso8601)) != nil,
                  row["is_downloadable"] == nil || row["is_downloadable"]?.boolValue != nil
            else { throw ComponentAdapterError.invalid }
            rev = stamp
            size = count
            modified = time
            hash = row["content_hash"]?.stringValue
            guard hash == nil || hash?.wholeMatch(of:/[a-f0-9]{64}/) != nil else { throw ComponentAdapterError.invalid }
            downloadable = hash != nil && row["is_downloadable"] != .bool(false)
        } else {
            guard row["rev"] == nil, row["size"] == nil else { throw ComponentAdapterError.invalid }
            rev = nil
            size = 0
            modified = ""
            hash = nil
            downloadable = false
        }
        version = try TaskBasis.fingerprint([scope,key,lower,name,rev ?? "",hash ?? "",String(size),
                                             String(downloadable),String(locked)])
    }

    func row(_ folder: String, history: Bool = false) -> CJ {
        let detail = rev.map { revision in
            ServiceRowText.details(["\(size) B", history ? "" : "rev " + revision])
        } ?? ""
        return .object(["id":.string(id),"title":.string(history ? rev ?? "" : name),
            "type":.string(history ? "version" : directory ? "folder" : "file"),"detail":.string(detail),
            "size":.int(size),"modified":.string(modified),"downloadable":.bool(downloadable && !history),
            "version":.string(history ? rev ?? "" : version),"path":.string(folder.isEmpty ? id : folder + "/" + id)])
    }
}

struct DropboxPage: Sendable {
    let entries: [CJ]
    let cursor: String
    let more: Bool

    init(_ value: CJ) throws {
        guard let entries = value["entries"]?.arrayValue, entries.count <= 2048,
              let cursor = value["cursor"]?.stringValue, (1...4096).contains(cursor.utf8.count),
              cursor.utf8.allSatisfy({ (33...126).contains($0) }), !cursor.contains("://"),
              let more = value["has_more"]?.boolValue else { throw ComponentAdapterError.invalid }
        self.entries = entries
        self.cursor = cursor
        self.more = more
    }
}

enum DropboxIssue: Error, Equatable {
    case reset, missing
}

/// Transport is supplied by ServiceSession. Tests can inspect the exact RPC
/// without an account or a second credential path.
struct DropboxAPI: Sendable {
    typealias Send = @Sendable (ServiceCommand, [String], [String:String], Int) async throws -> ServiceResponse
    let root: DropboxRoot
    let scope: String
    let send: Send

    static func decode(_ response: ServiceResponse) throws -> CJ {
        if response.status == 409, let value = try? ComponentJSONDocument.decode(response.body,path:"dropbox.error") {
            if value["error"]?[".tag"] == .string("reset") { throw DropboxIssue.reset }
            if value["error"]?[".tag"] == .string("path"),
               value["error"]?["path"]?[".tag"] == .string("not_found") { throw DropboxIssue.missing }
        }
        try response.requireSuccess()
        guard response.status == 200, OAuthStandardService.isJSON(response) else { throw ComponentAdapterError.invalid }
        let body = try ComponentJSONDocument.decode(response.body,path:"dropbox",maxDepth:20)
        guard body.objectValue != nil, body["error"] == nil else { throw ComponentAdapterError.invalid }
        return body
    }

    func rpc(_ route: [String], _ fields: [String:CJ]) async throws -> CJ {
        try Self.decode(await send(.query(.object(fields)),["2","files"] + route,[:],2 << 20))
    }

    func verify() async throws {
        let me = try Self.decode(await send(.query(.null),["2","users","get_current_account"],[:],65536))
        try root.verify(me)
    }

    func item(_ id: String, in parent: DropboxItem? = nil) async throws -> DropboxItem {
        guard DropboxRoot.validID(id), parent != nil || id == root.folder else { throw ComponentAdapterError.denied }
        let body = try await rpc(["get_metadata"],["path":.string(id),"include_has_explicit_shared_members":.bool(true),"include_deleted":.bool(false)])
        let value = try DropboxItem(body,scope:scope,parent:parent)
        guard id == value.id, parent != nil || (value.directory && value.lower.split(separator:"/").count == 1) else { throw ComponentAdapterError.conflict }
        return value
    }

    func page(_ folder: DropboxItem, cursor: String?, delta: Bool) async throws -> DropboxPage {
        if let cursor {
            return try DropboxPage(await rpc(["list_folder","continue"],["cursor":.string(cursor)]))
        }
        return try DropboxPage(await rpc(["list_folder"],[
            "path":.string(folder.id),"recursive":.bool(false),"include_mounted_folders":.bool(false),
            "include_has_explicit_shared_members":.bool(true),
            "include_deleted":.bool(delta),"include_non_downloadable_files":.bool(true),"limit":.int(100)
        ]))
    }

    struct Listing {
        var rows: [DropboxItem] = []
        var partial = false
    }

    func listing(_ parent: DropboxItem) async throws -> Listing {
        guard parent.directory else { throw ComponentAdapterError.denied }
        var cursor: String?
        var seen = Set<String>(), byID = [String:DropboxItem](), paths = Set<String>()
        var result = Listing()
        for count in 1...10 {
            try Task.checkCancellation()
            let response = try await page(parent,cursor:cursor,delta:false)
            for entry in response.entries {
                if DropboxItem.excluded(entry) { result.partial = true; continue }
                let child = try DropboxItem(entry,scope:scope,parent:parent)
                if let old = byID[child.id] {
                    guard old == child else { throw ComponentAdapterError.conflict }
                    continue
                }
                guard paths.insert(child.lower).inserted else { throw ComponentAdapterError.conflict }
                byID[child.id] = child
                result.rows.append(child)
                if result.rows.count >= 1000 { result.partial = true; return result }
            }
            guard response.more else { break }
            guard seen.insert(response.cursor).inserted else { throw ComponentAdapterError.conflict }
            cursor = response.cursor
            if count == 10 { result.partial = true }
        }
        return result
    }

    /// Prove each child from the actual parent listing *before* looking up
    /// that ID. A guessed ID outside this subtree must not become a query.
    func resolve(_ path: String) async throws -> DropboxItem {
        let chain = try root.chain(path)
        var current = try await item(root.folder)
        for id in chain {
            guard let child = try await listing(current).rows.first(where:{ $0.id == id && $0.directory }),
                  try await item(id,in:current) == child else { throw ComponentAdapterError.conflict }
            current = child
        }
        return current
    }

    func select(_ input: CJ, parent: DropboxItem) async throws -> DropboxItem {
        let key = try input.field("id"), version = try input.field("version")
        let draft = SyncDraft(id:key,baseVersion:version,content:input)
        guard DropboxRoot.validID(key),
              let listed = try await listing(parent).rows.first(where:{ $0.id == key }) else {
            throw ComponentAdapterError.conflict
        }
        let live = try await item(key,in:parent)
        guard live == listed else { throw ComponentAdapterError.conflict }
        try draft.compare(remote:live.row(""),version:live.version).requireUnchanged()
        return live
    }

    func history(_ file: DropboxItem, folder: String) async throws -> (rows:[CJ], partial:Bool) {
        guard !file.directory else { throw ComponentAdapterError.denied }
        let response = try await rpc(["list_revisions"],["path":.string(file.id),"mode":.string("id"),"limit":.int(100)])
        guard response["is_deleted"] == .bool(false), let entries = response["entries"]?.arrayValue,
              !entries.isEmpty, entries.count <= 100, entries.first?["rev"] == .string(file.rev ?? "")
        else { throw ComponentAdapterError.conflict }
        var result = [CJ](), seen = Set<String>()
        var partial = response["has_more"]?.boolValue ?? (entries.count == 100)
        for entry in entries {
            guard entry["id"] == .string(file.id) else { throw ComponentAdapterError.denied }
            // Old names or revisions from another folder must not be projected.
            guard entry["path_lower"] == .string(file.lower), !DropboxItem.excluded(entry) else {
                partial = true
                continue
            }
            let version = try DropboxItem(entry,scope:scope,tag:"file")
            guard let rev = version.rev, seen.insert(rev).inserted else { throw ComponentAdapterError.invalid }
            result.append(version.row(folder,history:true))
        }
        return (result,partial)
    }
}
