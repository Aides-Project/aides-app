import AidesCore
import Foundation

struct BloggerBlog: Sendable {
    let id, domain, name: String
    init(_ blog: CJ) throws {
        id = blog["id"]?.text ?? ""
        name = blog["name"]?.text ?? ""
        guard BloggerIntent.validID(id), blog["name"]?.stringValue != nil, name.utf8.count <= 1024, BloggerDraft.safe(name),
              blog["status"] == nil || blog["status"] == .string("LIVE"),
              let address = blog["url"]?.stringValue, let parts = URLComponents(string:address),
              let host = parts.host?.lowercased(), BloggerIntent.validDomain(host),
              ["https","http"].contains(parts.scheme), parts.user == nil, parts.password == nil,
              parts.port == nil, parts.query == nil, parts.fragment == nil, ["","/"].contains(parts.path)
        else { throw ComponentAdapterError.invalid }
        domain = host
    }
    var row: CJ { .object(["resource":.string(id),"domain":.string(domain),"title":.string(name)]) }
}

struct BloggerSite: Sendable {
    let blog: BloggerBlog
    let role, author: String
    var writable: Bool { role == "ADMIN" || role == "AUTHOR" }
    func requiresOwnership(of state: String) -> Bool { role == "AUTHOR" && state != "LIVE" }
    init(_ pair: CJ, selected: BloggerBlog) throws {
        guard let info = pair["blog_user_info"], let raw = pair["blog"] else { throw ComponentAdapterError.denied }
        blog = try BloggerBlog(raw)
        // Older responses may only carry the admin flag. A false flag
        // never implies author privileges.
        role = info["role"]?.text ?? (info["hasAdminAccess"] == .bool(true) ? "ADMIN" : "READER")
        author = info["userId"]?.text ?? ""
        guard blog.id == selected.id, blog.domain == selected.domain, BloggerIntent.validAuthor(author),
              info["blogId"] == .string(blog.id), ["ADMIN","AUTHOR","READER"].contains(role),
              info["hasAdminAccess"] == nil || info["hasAdminAccess"] == .bool(role == "ADMIN")
        else { throw ComponentAdapterError.denied }
    }
    var metadata: [String:CJ] {
        ["resource":.string(blog.id),"domain":.string(blog.domain),"author":.string(author),"role":.string(role)]
    }
}

struct BloggerPost: Sendable {
    let id, state, author, title, updated: String
    let labels: [String]
    let content, published, link, tag: String?
    let editable: Bool
    let body: String?

    static func date(_ stamp: String) -> Date? {
        guard stamp.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})/) != nil
        else { return nil }
        let parser = ISO8601DateFormatter()
        if let date = parser.date(from:stamp) { return date }
        parser.formatOptions.insert(.withFractionalSeconds)
        return parser.date(from:stamp)
    }

    init(_ value: CJ, site: BloggerSite, detail: Bool, tag: String? = nil) throws {
        id = value["id"]?.text ?? ""
        author = value["author"]?["id"]?.text ?? ""
        state = value["status"]?.text ?? ""
        title = value["title"]?.text ?? ""
        updated = value["updated"]?.text ?? ""
        published = value["published"]?.stringValue
        self.tag = tag
        let labelList = value["labels"] ?? .array([])
        labels = labelList.strings
        guard value["blog"]?["id"] == .string(site.blog.id), BloggerIntent.validID(id),
              BloggerIntent.validAuthor(author), ["LIVE","DRAFT","SCHEDULED"].contains(state),
              site.writable || state == "LIVE", !site.requiresOwnership(of:state) || site.author == author,
              value["title"] == nil || value["title"]?.stringValue != nil,
              title.utf8.count <= 2048, BloggerDraft.safe(title), Self.date(updated) != nil,
              value["published"] == nil || published != nil,
              published.map({ Self.date($0) != nil }) ?? true,
              labelList.arrayValue?.count == labels.count, labels.joined(separator:", ").utf8.count <= 2048,
              labels.allSatisfy({ BloggerDraft.safe($0) })
        else { throw ComponentAdapterError.invalid }
        // Published links are display data only. A custom domain may never
        // control the next API request or receive an OAuth header.
        if state == "LIVE", let address = value["url"]?.stringValue, address.utf8.count <= 2048,
           let url = URLComponents(string:address), url.scheme == "https", url.host?.lowercased() == site.blog.domain,
           url.user == nil, url.password == nil, url.port == nil, url.fragment == nil, url.query == nil,
           url.string == address, url.path.wholeMatch(of: #//[0-9]{4}/[0-9]{2}/[\p{L}\p{M}0-9_-]+\.html/#) != nil {
            link = address
        } else { link = nil }
        guard detail else { content = nil; body = nil; editable = false; return }
        guard let raw = value["content"]?.stringValue, raw.utf8.count <= 131072 else {
            throw ComponentAdapterError.limit
        }
        content = raw
        // Editing requires byte-for-byte round trip. Keep rich HTML inert
        // and read-only, including entities which cannot be decoded losslessly.
        let plain = raw.hasPrefix("<p>") && raw.hasSuffix("</p>") ? String(raw.dropFirst(3).dropLast(4)) : raw
        let decoded = plain.replacingOccurrences(of:"<br />",with:"\n")
            .replacingOccurrences(of:"&lt;",with:"<").replacingOccurrences(of:"&gt;",with:">")
            .replacingOccurrences(of:"&amp;",with:"&")
        let draft = try? BloggerDraft(.object(["title":.string(title),"body":.string(decoded),
                                               "labels":.string(labels.joined(separator:","))]))
        let reversible = draft?.html.utf8.elementsEqual(raw.utf8) == true && draft?.labels == labels
        editable = reversible && site.writable && state == "DRAFT" && site.author == author
        if reversible { body = decoded }
        else {
            let source = raw.unicodeScalars.filter {
                !$0.properties.isBidiControl && ($0.value == 10 || !CharacterSet.controlCharacters.contains($0))
            }
            body = String(source.prefix(8191)) + (source.count > 8191 ? "…" : "")
        }
    }

    var row: CJ {
        var fields: [String:CJ] = ["id":.string(id),"title":.string(title),"author":.string(author),
            "labels":.string(labels.joined(separator:",")),"state":.string(state),"updated":.string(updated)]
        if let body { fields["body"] = .string(body); fields["editable"] = .bool(editable) }
        if let link { fields["link"] = .string(link) }
        if let published { fields["published"] = .string(published) }
        return .object(fields)
    }

    func matches(_ draft: BloggerDraft) -> Bool {
        title.utf8.elementsEqual(draft.title.utf8) && content?.utf8.elementsEqual(draft.html.utf8) == true &&
            labels.count == draft.labels.count && zip(labels,draft.labels).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }
}

struct BloggerAPI: Sendable {
    let intent: BloggerIntent
    let send: @Sendable (ServiceCommand,[String],[URLQueryItem],[String:String]) async throws -> ServiceResponse
    static let root = ["blogger","v3"]
    static let blogs = root + ["users","self","blogs"]
    static let summary = "blog(id),id,status,author(id),updated,published,title,labels,url"
    var posts: [String] { Self.root + ["blogs",intent.blog,"posts"] }

    static func decode(_ response: ServiceResponse) throws -> CJ {
        try response.requireSuccess()
        guard [200,201].contains(response.status), OAuthStandardService.isJSON(response),
              let value = try? ComponentJSONDocument.decode(response.body,path:"blogger",maxDepth:16),
              value["error"] == nil else { throw ComponentAdapterError.invalid }
        return value
    }

    func result(_ rows: [CJ], site: BloggerSite? = nil, extra: [String:CJ] = [:], partial: Bool = false) -> CJ {
        var fields = site?.metadata ?? [:]
        fields.merge(extra) { _,new in new }
        fields["source"] = .string("blogger")
        fields["asOf"] = .string(Date.now.ISO8601Format())
        // Queue is a single aggregate. An empty collection would hide the
        // counts in clients that prioritize row rendering over scalar fields.
        if intent.operation != "queue" { fields["items"] = .array(rows) }
        fields["status"] = .string(partial ? "partial" : rows.isEmpty && ["posts","blogs"].contains(intent.operation) ? "empty" : "ok")
        return .object(fields)
    }

    func discover() async throws -> [BloggerBlog] {
        let value = try Self.decode(await send(.get,Self.blogs,[
            .init(name:"status",value:"LIVE"),.init(name:"fields",value:"items(id,name,url,status)")],[:]))
        guard let items = (value["items"] ?? .array([])).arrayValue, items.count <= 1000,
              value["nextPageToken"] == nil else { throw ComponentAdapterError.invalid }
        let blogs = try items.map(BloggerBlog.init)
        guard Set(blogs.map(\.id)).count == blogs.count else { throw ComponentAdapterError.conflict }
        return blogs
    }

    func site() async throws -> BloggerSite {
        guard let blog = try await discover().first(where: { $0.id == intent.blog })
        else { throw ComponentAdapterError.denied }
        let value = try Self.decode(await send(.get,Self.blogs + [blog.id],[
            .init(name:"maxPosts",value:"0"),
            .init(name:"fields",value:"blog(id,name,url,status),blog_user_info(userId,blogId,role,hasAdminAccess)")],[:]))
        return try BloggerSite(value,selected:blog)
    }

    func post(_ id: String, site: BloggerSite) async throws -> BloggerPost {
        guard BloggerIntent.validID(id) else { throw ComponentAdapterError.invalid }
        let response = try await send(.get,posts + [id],[
            .init(name:"view",value:site.role),.init(name:"fields",value:Self.summary + ",content")],[:])
        guard response.status != 404 else { throw ComponentAdapterError.conflict }
        let tag = response.headers["etag"].flatMap { $0.wholeMatch(of: #/"[A-Za-z0-9._+/=:-]{1,240}"/#) != nil ? $0 : nil }
        let value = try BloggerPost(Self.decode(response),site:site,detail:true,tag:tag)
        guard value.id == id else { throw ComponentAdapterError.denied }
        return value
    }

    func list(_ site: BloggerSite, state: String, page: Int, label: String = "",
              counts: Bool = false) async throws -> (rows:[CJ], count:Int, more:Bool) {
        guard ["DRAFT","LIVE","SCHEDULED"].contains(state), state == "LIVE" || site.writable,
              label.isEmpty || BloggerDraft.validLabel(label), (1...10).contains(page)
        else { throw ComponentAdapterError.denied }
        var pages = try ServicePagination(initial:ServiceEndpoint(official:BloggerIntent.origin).url(segments:posts),maxPages:11)
        // Only an author-scoped queue needs identity evidence. Admin counts
        // cover the whole blog, so do not request author IDs for them.
        let countFields = site.requiresOwnership(of:state) ? "blog(id),id,status,author(id)" : "blog(id),id,status"
        var query: [URLQueryItem] = [.init(name:"view",value:site.role),.init(name:"status",value:state),
            .init(name:"fetchBodies",value:"false"),.init(name:"fetchImages",value:"false"),
            .init(name:"orderBy",value:"UPDATED"),.init(name:"maxResults",value:"20"),
            .init(name:"fields",value:"nextPageToken,items(" + (counts ? countFields : Self.summary) + ")")]
        if !label.isEmpty { query.append(.init(name:"labels",value:label)) }
        var token: String?, ids = Set<String>()
        for index in 1...page {
            let args = query + (token.map { [URLQueryItem(name:"pageToken",value:$0)] } ?? [])
            let value = try Self.decode(await send(.get,posts,args,[:]))
            guard let items = (value["items"] ?? .array([])).arrayValue, items.count <= 20 else {
                throw ComponentAdapterError.invalid
            }
            var rows = [CJ]()
            for item in items {
                guard let id = item["id"]?.stringValue, BloggerIntent.validID(id), ids.insert(id).inserted,
                      item["blog"]?["id"] == .string(site.blog.id), item["status"] == .string(state)
                else { throw ComponentAdapterError.conflict }
                if counts {
                    guard !site.requiresOwnership(of:state) || item["author"]?["id"] == .string(site.author)
                    else { throw ComponentAdapterError.invalid }
                } else {
                    let post = try BloggerPost(item,site:site,detail:false)
                    guard label.isEmpty || post.labels.contains(label) else { throw ComponentAdapterError.conflict }
                    rows.append(post.row)
                }
            }
            if let cursor = value["nextPageToken"] {
                guard let next = cursor.stringValue, next.utf8.count <= 2048,
                      next.utf8.allSatisfy({ (33...126).contains($0) }), !next.contains("://")
                else { throw ComponentAdapterError.invalid }
                try pages.advance(cursor:next)
                token = next
            } else { token = nil }
            if index == page || token == nil {
                guard counts || index == page else { throw ComponentAdapterError.conflict }
                return (rows,ids.count,token != nil)
            }
        }
        throw ComponentAdapterError.limit
    }

    func read() async throws -> CJ {
        if intent.operation == "blogs" { return try await result(discover().map(\.row)) }
        let site = try await site()
        switch intent.operation {
        case "detail": return try await result([post(intent.post,site:site).row],site:site)
        case "posts":
            let requested = intent.input["page"]?.text ?? ""
            guard let page = Int(requested.isEmpty ? "1" : requested) else { throw ComponentAdapterError.invalid }
            let list = try await list(site,state:intent.input["state"]?.text ?? "DRAFT",page:page,
                                      label:intent.input["label"]?.text ?? "")
            return result(list.rows,site:site,extra:list.more && page < 10 ? ["next":.string(String(page+1))] : [:],
                          partial:list.more && page == 10)
        case "queue":
            let drafts = try await list(site,state:"DRAFT",page:10,counts:true)
            let scheduled = try await list(site,state:"SCHEDULED",page:10,counts:true)
            return result([],extra:["resource":.string(intent.blog),"drafts":.int(drafts.count),"scheduled":.int(scheduled.count)],
                          partial:drafts.more || scheduled.more)
        default: throw ComponentAdapterError.denied
        }
    }
}
