import AidesCore
import Foundation

/// "directory" grants only notebook discovery. A second, explicit resource
/// selection is required before the first section or page can be read.
struct OneNoteAPI: Sendable {
    let root: String
    let identity: String
    let write: Bool
    let send: @Sendable (ServiceCommand, [String], [URLQueryItem], Bool) async throws -> ServiceResponse

    struct Scope {
        let name: String
        let role: String
        let shared: Bool
        let writable: Bool
        let section: String
        let sectionName: String
        let version: String
    }

    struct Snapshot {
        let title: String
        let modified: String
        let version: String
        let content: OneNotePage
    }

    static func json(_ response: ServiceResponse, status: Int = 200) throws -> CJ {
        try response.requireSuccess()
        guard response.status == status, response.body.count <= 1 << 20,
              let result = try? JSONDecoder().decode(CJ.self,from:response.body),
              result.objectValue != nil, result["error"] == nil else { throw ComponentAdapterError.invalid }
        return result
    }

    func get(_ path: [String], _ query: [URLQueryItem] = []) async throws -> CJ {
        try Self.json(await send(.get,path,query,false))
    }

    func notebook() async throws -> (String,String,Bool) {
        guard OneNoteWire.valid(root) else { throw ComponentAdapterError.denied }
        let book = try await get(["notebooks",root])
        guard book["id"] == .string(root), let name = book["displayName"]?.stringValue,
              OneNoteWire.safe(name,limit:512), let role = book["userRole"]?.stringValue?.lowercased(),
              ["owner","contributor","reader"].contains(role), let shared = book["isShared"]?.boolValue
        else { throw ComponentAdapterError.denied }
        return (name,role,shared)
    }

    func scope(_ section: String, writing: Bool) async throws -> Scope {
        guard OneNoteWire.valid(section) else { throw ComponentAdapterError.invalid }
        let (name,role,shared) = try await notebook()
        let writable = write && ["owner","contributor"].contains(role)
        guard !writing || writable else { throw ComponentAdapterError.denied }
        let row = try await get(["sections",section])
        guard row["id"] == .string(section), row["parentNotebook"]?["id"] == .string(root),
              let sectionName = row["displayName"]?.stringValue, OneNoteWire.safe(sectionName,limit:512)
        else { throw ComponentAdapterError.denied }
        let version = try TaskBasis.fingerprint([identity,root,name,role,String(shared),section,sectionName,
                                                 row.field("lastModifiedDateTime")])
        return Scope(name:name,role:role,shared:shared,writable:writable,section:section,sectionName:sectionName,version:version)
    }

    func collection(path: [String], offset: Int, search: String = "", parent: String? = nil) async throws -> CJ {
        let pages = path.last == "pages"
        let size = 16
        var query = [URLQueryItem(name:"$top",value:String(size+1)),.init(name:"$skip",value:String(offset))]
        if !search.isEmpty {
            guard pages, OneNoteWire.safe(search,limit:128) else { throw ComponentAdapterError.invalid }
            let quoted = search.lowercased().replacingOccurrences(of:"'",with:"''")
            query.append(.init(name:"$filter",value:"contains(tolower(title),'\(quoted)')"))
        }
        let response = try await get(path,query)
        guard let values = response["value"]?.arrayValue, values.count <= size+1 else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        let rows: [CJ] = try values.map { row in
            guard let id = row["id"]?.stringValue, OneNoteWire.valid(id), seen.insert(id).inserted,
                  let title = row[pages ? "title" : "displayName"]?.stringValue,
                  title.isEmpty || OneNoteWire.safe(title,limit:512) else { throw ComponentAdapterError.invalid }
            if let parent, row[pages ? "parentSection" : "parentNotebook"]?["id"] != .string(parent) {
                throw ComponentAdapterError.denied
            }
            return .object(["id":.string(id),"label":.string(ServiceRowText.qualified(title, by: id))])
        }
        // Do not follow provider-supplied links. Reconstruct Graph's supported
        // $skip window from explicit user input on the next read.
        let more = rows.count > size || response["@odata.nextLink"]?.stringValue != nil
        guard !more || !rows.isEmpty else { throw ComponentAdapterError.invalid }
        return .object(["items":.array(Array(rows.prefix(size))),
                        "next":.string(more ? String(offset + min(rows.count,size)) : "")])
    }

    func meta(_ id: String, scope: Scope) async throws -> (String,String) {
        guard OneNoteWire.valid(id) else { throw ComponentAdapterError.invalid }
        let page = try await get(["pages",id],[.init(name:"$expand",value:"parentSection,parentNotebook")])
        guard page["id"] == .string(id), page["parentSection"]?["id"] == .string(scope.section),
              page["parentNotebook"]?["id"] == .string(root),
              let title = page["title"]?.stringValue, title.isEmpty || OneNoteWire.safe(title,limit:512),
              let modified = page["lastModifiedDateTime"]?.stringValue, OneNoteWire.safe(modified,limit:64)
        else { throw ComponentAdapterError.denied }
        return (title,modified)
    }

    func snapshot(_ id: String, scope: Scope) async throws -> Snapshot {
        let (title,modified) = try await meta(id,scope:scope)
        let response = try await send(.get,["pages",id,"content"],[.init(name:"includeIDs",value:"true")],true)
        try response.requireSuccess()
        guard response.status == 200 else { throw ComponentAdapterError.invalid }
        let page = try OneNotePage(response.body)
        guard try await meta(id,scope:scope) == (title,modified) else { throw ComponentAdapterError.conflict }
        let version = try TaskBasis.fingerprint([scope.version,id,title,modified,page.digest])
        return Snapshot(title:title,modified:modified,version:version,content:page)
    }

    func execute(_ operation: String, _ input: CJ) async throws -> CJ {
        let raw = input["offset"]?.text ?? ""
        guard let offset = Int(raw.isEmpty ? "0" : raw), (0...1_000_000).contains(offset),
              raw.isEmpty || String(offset) == raw, input["resource"] == .string(root) else { throw ComponentAdapterError.invalid }
        if operation == "browse" {
            if root == "directory" { return try await collection(path:["notebooks"],offset:offset) }
            let (name,role,shared) = try await notebook()
            let data = try await collection(path:["notebooks",root,"sections"],offset:offset,parent:root)
            return .object(["items":data["items"] ?? .array([]),"next":data["next"] ?? .string(""),
                            "notebook":.string(name),"role":.string(role),"shared":.bool(shared),
                            "writable":.bool(write && role != "reader")])
        }
        let section = input["section"]?.text ?? "", id = input["page"]?.text ?? ""
        if operation == "pages" || operation == "read" {
            if section.isEmpty || (operation == "read" && id.isEmpty) || root == "directory" {
                return .object(["items":.array([]),"next":.string("")])
            }
            let selected = try await scope(section,writing:false)
            if operation == "pages" {
                let data = try await collection(path:["sections",section,"pages"],offset:offset,
                                                search:input["search"]?.text ?? "",parent:section)
                return .object(["items":data["items"] ?? .array([]),"next":data["next"] ?? .string(""),
                                "version":.string(selected.version),"sectionName":.string(selected.sectionName)])
            }
            let original = try await snapshot(id,scope:selected)
            var rows = [CJ](), bytes = 0
            for (index,block) in original.content.blocks.enumerated().dropFirst(offset).prefix(40) {
                guard block.text.utf8.count <= 12_288 else {
                    if rows.isEmpty { throw ComponentAdapterError.limit }
                    break
                }
                bytes += try JSONEncoder().encode(block.text).count
                if bytes > 20_480 {
                    if rows.isEmpty { throw ComponentAdapterError.limit }
                    break
                }
                rows.append(.object(["ordinal":.string(String(index)),"text":.string(block.text),
                                     "editable":.bool(selected.writable && block.target != nil)]))
            }
            let next = offset + rows.count
            return .object(["items":.array(rows),"next":.string(next < original.content.blocks.count ? String(next) : ""),
                            "title":.string(original.title),"modified":.string(original.modified),
                            "location":.string([selected.name,selected.sectionName,original.title,id].joined(separator:" › ")),
                            "version":.string(original.version),"media":.int(original.content.mediaCount)])
        }
        guard write, ["preview","append","replace","create"].contains(operation) else { throw ComponentAdapterError.denied }
        let selected = try await scope(section,writing:true)
        let change = operation == "preview" ? input["change"]?.text ?? "" : operation
        guard ["append","replace","create"].contains(change) else { throw ComponentAdapterError.invalid }
        return try await mutate(change,input,scope:selected,preview:operation == "preview")
    }

    func mutate(_ operation: String, _ input: CJ, scope: Scope, preview: Bool) async throws -> CJ {
        let text = try input.field("text")
        guard OneNoteWire.safe(text,limit:8192,lines:true), let title = input["title"]?.stringValue else {
            throw ComponentAdapterError.invalid
        }
        func review(_ version: String) throws -> CJ? {
            let signature = try TaskBasis.fingerprint([operation,scope.version,version,title,text,
                                                       input["previous"]?.text ?? "",input["ordinal"]?.text ?? ""])
            guard preview else {
                guard input["review"] == .string(signature) else { throw ComponentAdapterError.conflict }
                return nil
            }
            let location = [scope.name,scope.sectionName,title,input["page"]?.text ?? ""].filter { !$0.isEmpty }
            return .object(["location":.string(location.joined(separator:" › ")),"shared":.bool(scope.shared),
                            "before":.string(input["previous"]?.text ?? ""),"after":.string(text),
                            "version":.string(version),"review":.string(signature)])
        }
        let id: String
        if operation == "create" {
            guard input["version"] == .string(scope.version) else { throw ComponentAdapterError.conflict }
            guard OneNoteWire.safe(title,limit:256) else { throw ComponentAdapterError.invalid }
            if let proposal = try review(scope.version) { return proposal }
            let response = try await send(.oneNoteCreate(title:title,text:text),["sections",scope.section,"pages"],[],false)
            let row = try Self.json(response,status:201)
            id = try row.field("id")
            let saved = try await snapshot(id,scope:scope)
            guard saved.title == title, saved.content.blocks.map(\.text) == [text] else { throw ComponentAdapterError.unknown }
        } else {
            id = try input.field("page")
            let old = try await snapshot(id,scope:scope)
            guard input["version"] == .string(old.version), title == old.title else { throw ComponentAdapterError.conflict }
            let ordinal = operation == "replace" ? try input.field("ordinal") : nil
            var target = "body"
            if let ordinal {
                let previous = try input.field("previous")
                guard previous != text else { throw ComponentAdapterError.invalid }
                target = try old.content.replacing(ordinal,previous:previous)
            }
            if let proposal = try review(old.version) { return proposal }
            let response = try await send(.oneNotePatch(target:target,text:text),["pages",id,"content"],[],false)
            try response.requireSuccess()
            guard response.status == 204 else { throw ComponentAdapterError.unknown }
            let saved = try await snapshot(id,scope:scope)
            guard saved.title == title, old.content.verifies(saved.content,ordinal:ordinal,text:text)
            else { throw ComponentAdapterError.unknown }
        }
        return .object(["id":.string(id),"title":.string(title),"readBack":.bool(true)])
    }
}
