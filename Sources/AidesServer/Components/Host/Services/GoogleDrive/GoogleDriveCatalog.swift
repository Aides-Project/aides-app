import AidesCore
import Foundation

struct DriveRefusal: Error {
    let status: String
    var retry: Int?
    var error: ComponentAdapterError { status == "restricted" ? .denied : .unavailable }

    static func check(_ response: ServiceResponse) throws {
        switch response.status {
        case 200: return
        case 404,409,410,412: throw ComponentAdapterError.conflict
        case 403:
            let problem = try? JSONDecoder().decode(CJ.self,from:response.body)
            let reason = problem?["error"]?["errors"]?.list.first?["reason"]?.stringValue ?? ""
            if ["rateLimitExceeded","userRateLimitExceeded","dailyLimitExceeded","storageQuotaExceeded"].contains(reason) {
                throw DriveRefusal(status:"rateLimited",retry:response.retryAfter)
            }
            throw DriveRefusal(status:"restricted")
        case 401: throw DriveRefusal(status:"restricted")
        case 429,503: throw DriveRefusal(status:"rateLimited",retry:response.retryAfter)
        case 500...599: throw DriveRefusal(status:"unavailable")
        default: throw ComponentAdapterError.failed
        }
    }

    static func json(_ response: ServiceResponse) throws -> CJ {
        try check(response)
        guard OAuthStandardService.isJSON(response),
              let data = try? ComponentJSONDocument.decode(response.body,path:"drive"),
              data.objectValue != nil, data["error"] == nil else { throw ComponentAdapterError.invalid }
        return data
    }
}

struct GoogleDriveListing: Sendable {
    var items = [GoogleDriveItem]()
    var partial = false

    func page(_ offset: Int, query: String = "") throws -> (items:[GoogleDriveItem], next:Int?, status:String) {
        guard (0...10000).contains(offset), query.utf8.count <= 1024 else { throw ComponentAdapterError.invalid }
        let matches = items.filter { query.isEmpty || $0.name.range(of:query,options:[.caseInsensitive,.diacriticInsensitive]) != nil }
        let page = Array(matches.dropFirst(offset).prefix(100))
        let next = offset + page.count
        return (page,next < matches.count ? next : nil,partial ? "partial" : page.isEmpty ? "empty" : "ok")
    }
}

/// No provider cursor is accepted from the caller. Rebuild the bounded listing
/// under the current grant, including when a later page is requested.
struct GoogleDriveCatalog: Sendable {
    typealias Read = @Sendable ([String], [URLQueryItem], Int) async throws -> ServiceResponse
    let scope: String
    let read: Read
    static let files = ["drive","v3","files"]
    static let shared = URLQueryItem(name:"supportsAllDrives",value:"true")
    static let metadata = [shared, URLQueryItem(name:"fields",value:GoogleDriveItem.fields)]

    func metadata(_ id: String) async throws -> GoogleDriveItem {
        guard GoogleDriveItem.valid(id) else { throw ComponentAdapterError.invalid }
        let value = try DriveRefusal.json(await read(Self.files + [id],Self.metadata,65_536))
        let row = try GoogleDriveItem(value,scope:scope)
        guard row.id == id else { throw ComponentAdapterError.conflict }
        return row
    }

    /// Only the paired owner's explicit setup action can request choices
    /// without a bound parent. Runtime browsing always supplies an item.
    func choices() async throws -> GoogleDriveListing { try await listing(nil) }

    func children(_ parent: GoogleDriveItem) async throws -> GoogleDriveListing {
        guard parent.directory, parent.canList else { throw ComponentAdapterError.denied }
        let result = try await listing(parent)
        guard try await metadata(parent.id).version == parent.version else { throw ComponentAdapterError.conflict }
        return result
    }

    private func listing(_ directory: GoogleDriveItem?) async throws -> GoogleDriveListing {
        let predicate = directory.map { "'\($0.id)' in parents and trashed = false" } ?? "trashed = false"
        var query: [URLQueryItem] = [
            Self.shared, .init(name:"includeItemsFromAllDrives",value:"true"),
            .init(name:"spaces",value:"drive"), .init(name:"pageSize",value:"100"),
            .init(name:"orderBy",value:"name_natural,createdTime"),
            .init(name:"q",value:predicate),
            .init(name:"fields",value:"nextPageToken,incompleteSearch,files(" + GoogleDriveItem.fields + ")")
        ]
        if let drive = directory?.drive {
            query.append(.init(name:"corpora",value:"drive"))
            query.append(.init(name:"driveId",value:drive))
        } else {
            query.append(.init(name:"corpora",value:"user"))
        }
        var result = GoogleDriveListing(), cursor = [URLQueryItem]()
        var visited = Set<String>(), seen = Set<String>()
        for _ in 0..<10 {
            try Task.checkCancellation()
            let value: CJ
            do {
                value = try DriveRefusal.json(await read(Self.files,query + cursor,2 << 20))
            } catch let refusal as DriveRefusal where !result.items.isEmpty &&
                    ["unavailable","rateLimited"].contains(refusal.status) {
                // A truncated listing is safe for browsing only. Never infer
                // vacancy from it or reuse earlier rows after lost access.
                result.partial = true
                return result
            }
            guard let rows = value["files"]?.arrayValue, rows.count <= 100 else { throw ComponentAdapterError.invalid }
            if value["incompleteSearch"] != nil && value["incompleteSearch"] != .bool(false) { result.partial = true }
            for row in rows {
                guard let item = try? GoogleDriveItem(row,scope:scope),
                      directory == nil || (item.parent == directory?.id && item.drive == directory?.drive) else {
                    result.partial = true
                    continue
                }
                guard seen.insert(item.id).inserted else { throw ComponentAdapterError.conflict }
                result.items.append(item)
            }
            guard value["nextPageToken"] != nil else { return result }
            guard let token = value["nextPageToken"]?.stringValue, (1...4096).contains(token.utf8.count),
                  token.rangeOfCharacter(from:.controlCharacters) == nil, visited.insert(token).inserted
            else { throw ServiceTransportError.pagination }
            cursor = [.init(name:"pageToken",value:token)]
        }
        result.partial = true
        return result
    }

    /// Do not even probe an untrusted ID before finding it in a live listing.
    /// Re-open every ancestor after descending to catch moves during traversal.
    func resolve(root: String, folder: String) async throws -> GoogleDriveItem {
        let ids = folder.isEmpty ? [] : folder.components(separatedBy:"/")
        guard ids.count <= 8, ids.allSatisfy(GoogleDriveItem.valid), !ids.contains(root),
              Set(ids).count == ids.count else { throw ComponentAdapterError.denied }
        var current = try await metadata(root)
        var ancestors = [GoogleDriveItem]()
        for id in ids {
            let listing = try await children(current)
            guard let child = listing.items.first(where:{ $0.id == id && $0.directory }),
                  try await metadata(id).version == child.version else { throw ComponentAdapterError.denied }
            ancestors.append(current)
            current = child
        }
        for ancestor in ancestors.reversed() {
            guard try await metadata(ancestor.id).version == ancestor.version else { throw ComponentAdapterError.conflict }
        }
        return current
    }

    func select(root: String, folder: String, id: String, version: String) async throws -> GoogleDriveItem {
        let parent = try await resolve(root:root,folder:folder)
        if !parent.directory {
            guard parent.id == id, parent.version == version, folder.isEmpty else { throw ComponentAdapterError.conflict }
            return parent
        }
        guard let entry = try await children(parent).items.first(where:{ $0.id == id }),
              entry.version == version, try await metadata(id).version == version,
              try await resolve(root:root,folder:folder).version == parent.version
        else { throw ComponentAdapterError.conflict }
        return entry
    }
}
