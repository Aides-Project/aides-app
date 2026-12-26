import AidesCore
import Foundation

struct ConfluenceAPI: Sendable {
    let scope: ConfluenceScope
    let send: @Sendable (ServiceCommand,[String],[URLQueryItem]) async throws -> CJ

    struct Space: Equatable, Sendable {
        let site, key, name: String
    }

    func authorize() async throws -> Space {
        let user = try await send(.get,["me"],[])
        guard user["account_id"] == .string(scope.subject) else { throw ComponentAdapterError.denied }
        let access = try await send(.get,["oauth","token","accessible-resources"],[])
        let matches = access.list.filter {
            $0["id"] == .string(scope.cloud) && scope.required.isSubset(of:$0["scopes"]?.strings ?? [])
        }
        guard matches.count == 1, let url = matches[0]["url"]?.stringValue,
              url.wholeMatch(of:#/https://[a-z0-9][a-z0-9-]{0,61}[a-z0-9]\.atlassian\.net/#) != nil
        else { throw ComponentAdapterError.denied }
        let space = try await send(.get,scope.v2 + ["spaces",scope.space],[])
        guard space["id"] == .string(scope.space), space["status"] == .string("current"),
              let key = space["key"]?.stringValue, key.wholeMatch(of:/[~A-Za-z0-9:_-]{1,128}/) != nil,
              let name = space["name"]?.stringValue, ConfluenceScope.safe(name,bytes:512)
        else { throw ComponentAdapterError.denied }
        _ = try await fetch(scope.root)
        return Space(site:url,key:key,name:name)
    }

    func fetch(_ id: String, state: String = "current", version: Int? = nil, content: Bool = false) async throws -> ConfluencePage {
        let path = scope.v2 + ["pages",try ConfluenceScope.identifier(id)]
        var query: [URLQueryItem] = []
        if content { query.append(.init(name:"body-format",value:"atlas_doc_format")) }
        if let version { query.append(.init(name:"version",value:String(version))) }
        else { query.append(.init(name:"status",value:state)) }
        if state == "draft" { query.append(.init(name:"get-draft",value:"true")) }
        let data = try await send(.get,path,query)
        let page = try ConfluencePage(data,scope:scope,id:id,state:state,content:content)
        if let version, page.version != version { throw ComponentAdapterError.conflict }
        return page
    }

    /// CQL can lag a move. Check the live hierarchy before exposing even a title.
    func ancestors(_ page: ConfluencePage) async throws -> [String] {
        let result = try await send(.get,scope.v2 + ["pages",page.id,"ancestors"],[.init(name:"limit",value:"25")])
        guard let list = result["results"]?.arrayValue, list.count < 25, result["_links"]?["next"] == nil
        else { throw ComponentAdapterError.limit }
        let ids = try list.map { item in
            guard item["type"] == .string("page") else { throw ComponentAdapterError.denied }
            return try ConfluenceScope.identifier(item["id"]?.stringValue)
        }
        guard Set(ids).count == ids.count, !ids.contains(page.id), ids.last ?? "" == page.parent,
              page.id == scope.root || ids.contains(scope.root) else { throw ComponentAdapterError.denied }
        return ids
    }

    func checked(_ id: String, draft: Bool = false, content: Bool = true) async throws -> ConfluencePage {
        let state = draft ? "draft" : "current"
        let metadata = try await fetch(id,state:state)
        if id != scope.root { _ = try await ancestors(metadata) }
        guard content else { return metadata }
        let page = try await fetch(id,state:state,content:true)
        guard page.parent == metadata.parent, page.version == metadata.version else { throw ComponentAdapterError.conflict }
        if id != scope.root { _ = try await ancestors(page) }
        return page
    }

    func row(_ page: ConfluencePage, space: Space) -> [String:CJ] {
        let link = "\(space.site)/wiki/pages/viewpage.action?pageId=\(page.id)" +
            (page.state == "historical" ? "&pageVersion=\(page.version)" : "")
        var fields: [String:CJ] = ["id":.string(page.id),"parent":.string(page.parent),"title":.string(page.title),
            "version":.string(String(page.version)),"state":.string(page.state),"updated":.string(page.updated),
            "link":.string(link)]
        if let body = page.body {
            fields["body"] = .string(body.plain)
            let range = body.lines.count > 1 ? "1–\(body.lines.count)" : "1"
            fields["citation"] = .string("\(space.name) [\(space.key)] · \(page.title) · v\(page.version) · ¶\(range) · \(link)")
            fields["paragraphs"] = .string(body.lines.enumerated().map { "¶\($0.offset + 1) \($0.element)" }.joined(separator:"\n"))
        }
        return fields
    }

    func result(_ space: Space, rows: [CJ], partial: Bool = false, next: String = "") -> CJ {
        .object(["status":.string(partial ? "partial" : rows.isEmpty ? "empty" : "ok"),
                 "resource":.string(scope.resource),"site":.string(space.site),"space":.string(space.name),
                 "root":.string(scope.root),"items":.array(rows),"next":.string(next),"asOf":.string(Date().ISO8601Format())])
    }

    func detail(_ space: Space) async throws -> CJ {
        let page = try await checked(scope.id,draft:scope.operation == "draft")
        guard let version = Int(scope.text("version")), version != page.version else {
            return result(space,rows:[.object(row(page,space:space))])
        }
        guard version < page.version else { throw ComponentAdapterError.invalid }
        let prior = try await fetch(scope.id,state:"historical",version:version,content:true)
        guard prior.parent == page.parent, let old = prior.body, let current = page.body,
              try await checked(scope.id,content:false).version == page.version else { throw ComponentAdapterError.conflict }
        if scope.operation == "diff" {
            var fields = row(page,space:space)
            fields["changes"] = .string(current.changes(from:old))
            return result(space,rows:[.object(fields)])
        }
        return result(space,rows:[.object(row(prior,space:space))])
    }

    func listing(_ space: Space) async throws -> CJ {
        let tree = scope.operation == "tree"
        if tree && scope.id != scope.root { _ = try await checked(scope.id,content:false) }
        let condition = tree ? "parent = \(scope.id)" : "(id = \(scope.root) OR ancestor = \(scope.root))"
        var cql = "type = page AND space = \"\(space.key)\" AND \(condition)"
        if scope.operation == "search" { cql += " AND text ~ \"\(scope.text("query"))\"" }
        cql += " ORDER BY lastmodified DESC"
        let path = scope.api + ["rest","api","content","search"]
        let size = scope.widget ? 5 : 10
        var pages = try ServicePagination(initial:ServiceEndpoint(official:ConfluenceScope.origin).url(segments:path))
        var seen = Set<String>(), cursor: String?
        for index in 1...scope.page {
            try Task.checkCancellation()
            var query = [URLQueryItem(name:"cql",value:cql),.init(name:"limit",value:String(size))]
            if let cursor { query.append(.init(name:"cursor",value:cursor)) }
            let response = try await send(.get,path,query)
            guard let results = response["results"]?.arrayValue, results.count <= size,
                  response["size"]?.intValue == results.count else { throw ComponentAdapterError.invalid }
            let ids = try results.map { entry in
                let id = try ConfluenceScope.identifier(entry["id"]?.stringValue)
                guard entry["type"] == .string("page"), entry["status"] == .string("current"),
                      seen.insert(id).inserted else { throw ComponentAdapterError.conflict }
                return id
            }
            cursor = nil
            if let next = response["_links"]?["next"] {
                guard let raw = next.stringValue, let link = URLComponents(string:raw),
                      link.scheme == nil, link.host == nil, link.fragment == nil,
                      ["/rest/api/content/search","/wiki/rest/api/content/search"].contains(link.percentEncodedPath),
                      let tokens = link.queryItems?.filter({ $0.name == "cursor" }), tokens.count == 1,
                      let token = tokens[0].value, token.wholeMatch(of:/[A-Za-z0-9_+=-]{1,2048}/) != nil
                else { throw ServiceTransportError.pagination }
                try pages.advance(cursor:token)
                cursor = token
            }
            if index < scope.page {
                guard cursor != nil else { throw ComponentAdapterError.conflict }
                continue
            }
            var rows = [CJ]()
            for id in ids {
                do {
                    let page = try await checked(id,content:false)
                    guard !tree || page.parent == scope.id else { continue }
                    rows.append(.object(row(page,space:space)))
                } catch ComponentAdapterError.denied, is ConfluenceMissing { continue }
            }
            let more = cursor != nil
            return result(space,rows:rows,partial:more || rows.count != ids.count,
                          next:more && index < 10 && !scope.widget ? String(index + 1) : "")
        }
        throw ComponentAdapterError.invalid
    }
}
