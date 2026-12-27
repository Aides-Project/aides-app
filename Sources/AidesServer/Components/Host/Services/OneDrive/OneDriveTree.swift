import AidesCore
import Foundation

extension OneDrive {
    static let fields = "id,name,eTag,cTag,webUrl,size,lastModifiedDateTime,folder,file,parentReference,remoteItem,deleted,root,package"
    static let metadata = [URLQueryItem(name:"$select",value:fields)]

    struct Item: Sendable {
        let id: String
        let parent: String
        // Built only from proven Graph children, never caller-supplied IDs.
        let ancestors: [String]
        let name: String
        let size: Int
        let etag: String
        let contentTag: String?
        let tenantHost: String?
        let modified: Date
        let directory: Bool
        let version: String

        func row(_ folder: String) -> CJ {
            let time = modified.ISO8601Format()
            return .object(["id":.string(id),"title":.string(name),"type":.string(directory ? "folder":"file"),
                            "size":.int(size),"modified":.string(time),"detail":.string(ServiceRowText.fileDetails(time, bytes: size)),
                            "path":.string(folder.isEmpty ? id : folder + "/" + id),"version":.string(version)])
        }
    }

    static func validDate(_ row: CJ) throws -> Date {
        let raw = try row.field("lastModifiedDateTime")
        guard let value = (try? Date(raw,strategy:.iso8601)) ??
                (try? Date(raw,strategy:.iso8601.time(includingFractionalSeconds:true)))
        else { throw ComponentAdapterError.invalid }
        return value
    }

    static func leaf(_ value: String) throws -> String {
        let forbidden = CharacterSet(charactersIn:"/\\:*?\"<>|\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}\u{2066}\u{2067}\u{2068}\u{2069}")
        guard (1...255).contains(value.utf8.count), !value.hasSuffix("."),
              value == value.trimmingCharacters(in:.whitespacesAndNewlines),
              value.rangeOfCharacter(from:forbidden.union(.controlCharacters)) == nil
        else { throw ComponentAdapterError.invalid }
        return value
    }

    func parse(_ row: CJ, parent: String? = nil, ancestors: [String] = []) throws -> Item {
        let id = try row.field("id"), tag = try row.field("eTag")
        let folder = row["folder"]?.objectValue != nil
        guard row["parentReference"]?["driveId"] == .string(drive),
              let owner = row["parentReference"]?["id"]?.stringValue, Self.validID(owner), owner != id,
              parent == nil || parent == owner, Self.validID(id), row["remoteItem"] == nil,
              row["deleted"] == nil, row["root"] == nil, row["package"] == nil,
              folder != (row["file"]?.objectValue != nil), let size = row["size"]?.intValue, size >= 0,
              tag.wholeMatch(of:/"[!#-~]{1,256}"/) != nil else { throw ComponentAdapterError.denied }
        let contentTag = row["cTag"]?.stringValue
        if let contentTag, contentTag.wholeMatch(of:/"[!#-~]{1,256}"/) == nil {
            throw ComponentAdapterError.invalid
        }
        let name = try Self.leaf(row.field("name"))
        let tenantHost = try Self.tenant(row["webUrl"]?.stringValue)
        let version = try TaskBasis.fingerprint([scope,owner,id,tag,name,String(size),tenantHost ?? "",
                                                 folder ? "folder" : "file", contentTag ?? ""])
        return try Item(id:id,parent:owner,ancestors:ancestors,name:name,size:size,etag:tag,contentTag:contentTag,
                        tenantHost:tenantHost,modified:Self.validDate(row),
                        directory:folder,version:version)
    }

    func item(_ id: String, parent: String? = nil) async throws -> Item {
        guard Self.validID(id) else { throw ComponentAdapterError.invalid }
        let result = try parse(checked(await session.send(.get,path:path + [id],query:Self.metadata)),parent:parent)
        guard result.id == id else { throw ComponentAdapterError.conflict }
        return result
    }

    struct Listing {
        var rows = [Item]()
        var partial = false
    }

    /// Follow only exact same-path Graph pages. Never use a caller's opaque
    /// item ID as an address until proven a member of this directory.
    func list(_ directory: Item) async throws -> Listing {
        guard directory.directory else { throw ComponentAdapterError.denied }
        let route = path + [directory.id,"children"]
        let query = Self.metadata + [.init(name:"$top",value:"100")]
        let endpoint = try session.endpoint()
        let initial = try endpoint.url(segments:route,query:query)
        var seen = ServicePagination(initial:initial,maxPages:4)
        var response = try await session.send(.get,path:route,query:query)
        let ancestors = directory.ancestors + [directory.id]
        var result = Listing(), found = [String:String]()
        for index in 0..<4 {
            let body = try checked(response)
            guard let rows = body["value"]?.arrayValue, rows.count <= 200 else { throw ComponentAdapterError.limit }
            for row in rows {
                try Task.checkCancellation()
                guard let entry = try? parse(row,parent:directory.id,ancestors:ancestors),
                      !ancestors.contains(entry.id), entry.id != root,
                      entry.tenantHost == directory.tenantHost else { result.partial = true; continue }
                if let previous = found[entry.id] {
                    guard previous == entry.version else { throw ComponentAdapterError.conflict }
                    continue
                }
                found[entry.id] = entry.version
                result.rows.append(entry)
            }
            guard body["@odata.nextLink"] != nil else { break }
            guard index < 3 else { result.partial = true; break }
            let link = try body.field("@odata.nextLink")
            try seen.advance(cursor:link)
            let url = try endpoint.validate(link)
            let alternate = "/v1.0/drives('" + drive + "')/items('" + directory.id + "')/children"
            let allowed = [initial.path(percentEncoded:false),alternate]
            guard allowed.contains(url.path(percentEncoded:false)),
                  let base = link.split(separator:"?",maxSplits:1).first else {
                throw ServiceTransportError.pagination
            }
            var pages = try ServicePagination(initial:endpoint.validate(String(base)))
            response = try await session.next(link,pages:&pages) { items in
                OutlookMail.validPage(items.map {
                    URLQueryItem(name:$0.name == "$skipToken" ? "$skiptoken" : $0.name,value:$0.value)
                },query)
            }
        }
        let after = try await item(directory.id,parent:directory.parent)
        guard after.version == directory.version, after.contentTag == directory.contentTag else {
            throw ComponentAdapterError.conflict
        }
        // A nested folder can keep its own parent and eTag while an
        // ancestor moves outside the selected root during pagination.
        for index in directory.ancestors.indices.reversed() where index > 0 {
            let ancestor = try await item(directory.ancestors[index],parent:directory.ancestors[index - 1])
            guard ancestor.directory, ancestor.tenantHost == directory.tenantHost else {
                throw ComponentAdapterError.conflict
            }
        }
        return result
    }

    func resolve(_ relative: String) async throws -> Item {
        let steps = relative.isEmpty ? [] : relative.components(separatedBy:"/")
        guard steps.count <= 5, steps.allSatisfy(Self.validID), !steps.contains(root),
              Set(steps).count == steps.count else { throw ComponentAdapterError.denied }
        var here = try await item(root)
        guard here.directory else { throw ComponentAdapterError.denied }
        for step in steps {
            guard let child = try await list(here).rows.first(where:{ $0.id == step && $0.directory }) else {
                throw ComponentAdapterError.denied
            }
            here = child
        }
        if !steps.isEmpty {
            guard try await item(here.id,parent:here.parent).version == here.version else {
                throw ComponentAdapterError.conflict
            }
        }
        return here
    }

    func selected() async throws -> Item {
        let id = try input.field("id"), version = try input.field("version")
        let directory = try await resolve(folder)
        guard let row = try await list(directory).rows.first(where:{ $0.id == id }), row.version == version,
              try await item(id,parent:directory.id).version == version else { throw ComponentAdapterError.conflict }
        return row
    }

    func browse() async throws -> CJ {
        let recent = operation == "recent", query = input["query"]?.stringValue ?? ""
        // Signed older packages have closed schemas. Only issue a continuation
        // when the operation can both receive and return the page position.
        let schema = session.request.operation
        let paged = !recent && schema["input"]?["properties"]?["offset"]?["type"] == .string("integer")
            && schema["output"]?["properties"]?["next"]?["type"] == .string("integer")
        guard query.utf8.count <= 256, input["query"] == nil || input["query"]?.stringValue != nil,
              let offset = (input["offset"] ?? .int(0)).intValue, (0...10000).contains(offset),
              paged || offset == 0 else { throw ComponentAdapterError.invalid }
        let directory = try await resolve(folder)
        let list = try await list(directory)
        let matches = list.rows.filter {
            query.isEmpty || $0.name.range(of:query, options:[.caseInsensitive,.diacriticInsensitive]) != nil
        }
        let rows = recent ? matches.sorted { $0.modified > $1.modified } : matches
        guard offset <= rows.count else { throw ComponentAdapterError.conflict }
        let page = rows.dropFirst(offset).prefix(recent ? 10 : 100)
        let more = !recent && offset + page.count < rows.count
        return result(page.map { $0.row(folder) }, version:directory.version,
                      status:list.partial || (more && !paged) ? "partial" : nil,
                      next:more && paged ? offset + page.count : nil)
    }

    func details() async throws -> CJ {
        let entry = try await selected()
        guard operation == "versions" else { return result([entry.row(folder)],version:entry.version) }
        guard !entry.directory else { throw ComponentAdapterError.denied }
        let body = try checked(await session.send(.get,path:path + [entry.id,"versions"]))
        guard let rows = body["value"]?.arrayValue, rows.count <= 512 else { throw ComponentAdapterError.limit }
        let history = try rows.prefix(50).map { row -> CJ in
            let id = try row.field("id"), modified = try Self.validDate(row).ISO8601Format()
            guard id.wholeMatch(of:/[0-9A-Za-z._-]{1,100}/) != nil, let size = row["size"]?.intValue, size >= 0
            else { throw ComponentAdapterError.invalid }
            return .object(["id":.string(entry.id),"title":.string(id),"type":.string("version"),
                            "size":.int(size),"modified":.string(modified),"detail":.string(ServiceRowText.fileDetails(modified, bytes: size)),
                            "path":entry.row(folder)["path"] ?? .string(""),"version":.string(id)])
        }
        _ = try await selected()
        return result(history,version:entry.version,status:body["@odata.nextLink"] != nil || rows.count > 50 ? "partial" : nil)
    }
}
