import AidesCore
import Foundation

/// Shared across requests on the host. Backoff applies even on a 200.
actor ZoteroThrottle {
    static let shared = ZoteroThrottle()
    private var until = ContinuousClock.now
    private var active = 0

    func perform(_ send: @Sendable () async throws -> ServiceResponse) async throws -> ServiceResponse {
        let now = ContinuousClock.now
        guard now >= until, active < 3 else {
            throw SyncFailure.rateLimited(seconds:max(1,Int((until - now).components.seconds) + 1))
        }
        active += 1
        defer { active -= 1 }
        let response = try await send()
        let retry = [429,503].contains(response.status) ? response.retryAfter ?? 60 : 0
        let delay = max(retry,Int(response.headers["backoff"] ?? "") ?? 0)
        if delay > 0 {
            until = max(until, .now + .seconds(min(delay,86_400)))
        }
        return response
    }
}

struct ZoteroAPI: Sendable {
    typealias Exchange = @Sendable (ServiceCommand, [String], [URLQueryItem], [String:String]) async throws -> ServiceResponse
    let library: ZoteroLibrary
    let input: CJ
    let exchange: Exchange
    static let books = "-attachment || note || annotation"

    func value(_ key: String, limit: Int = 512) throws -> String {
        guard let field = input[key] else { return "" }
        guard let raw = field.stringValue, raw.utf8.count <= limit,
              raw.rangeOfCharacter(from:.controlCharacters) == nil else { throw ComponentAdapterError.invalid }
        return raw.trimmingCharacters(in:.whitespacesAndNewlines)
    }

    func offset() throws -> Int {
        let text = try value("start",limit:7)
        if text.isEmpty { return 0 }
        guard let n = Int(text), n >= 0, String(n) == text else { throw ComponentAdapterError.invalid }
        return n
    }

    func request(_ path: [String], query: [String:String] = [:],
                 command: ServiceCommand = .get, headers: [String:String] = [:]) async throws -> ServiceResponse {
        let response = try await exchange(command, path, query.sorted { $0.key < $1.key }.map {
            URLQueryItem(name:$0.key,value:$0.value)
        }, headers)
        switch response.status {
        case 200, 204: return response
        case 401,403: throw ComponentAdapterError.denied
        case 409,412: throw ComponentAdapterError.conflict
        case 429,503: throw SyncFailure.rateLimited(seconds:response.retryAfter ?? 60)
        case 400: throw ComponentAdapterError.invalid
        case 404: throw ComponentAdapterError.unavailable
        default: throw ComponentAdapterError.failed
        }
    }

    static func decode(_ response: ServiceResponse) throws -> CJ {
        // The duplicate-key validator requires an object root. Preserve the
        // entire original byte sequence, including top-level item arrays.
        var wrapped = Data(#"{"response":"#.utf8)
        wrapped.append(response.body)
        wrapped.append(125)
        guard response.status == 200,
              let document = try? ComponentJSONDocument.decode(wrapped,path:"zotero",
                    unsignedNumberKeys:["version","userID"]),
              document.objectValue?.count == 1, let value = document["response"] else {
            throw ComponentAdapterError.invalid
        }
        return value
    }

    func verify(subject: String, operation: String, writing: Bool) async throws {
        let identity = try Self.decode(await request(["keys","current"]))
        try library.verify(identity,subject:subject,operation:operation,writing:writing)
        if library.group && writing {
            try library.verifyGroupWrite(Self.decode(await request(library.path)),subject:subject)
        }
    }

    struct Page: Sendable {
        let rows: [CJ]
        let version: Int
        let next: Int?
        // Only unfiltered transport pages have an authoritative row count.
        var providerTotal: Int?
    }

    func page(_ path: [String], query: [String:String] = [:], start: Int, limit: Int) async throws -> Page {
        var fields = query
        fields["limit"] = String(limit)
        fields["start"] = String(start)
        let response = try await request(library.path + path,query:fields)
        guard let total = Int(response.headers["total-results"] ?? ""), total >= 0,
              let version = Int(response.headers["last-modified-version"] ?? ""),
              (0...9_007_199_254_740_991).contains(version),
              let rows = try Self.decode(response).arrayValue, rows.count == max(0,min(limit,total - start))
        else { throw ComponentAdapterError.invalid }
        return Page(rows:rows,version:version,next:start + rows.count < total ? start + rows.count : nil,providerTotal:total)
    }

    func result(_ rows: [CJ], status: String? = nil, next: Int? = nil, asOf: String? = nil) -> CJ {
        let header: [String:CJ] = [
            "source": .string("Zotero"), "library": .string(library.resource),
            "checked": .string(asOf ?? Date.now.ISO8601Format()),
            "status": .string(status ?? (next != nil ? "partial" : rows.isEmpty ? "empty" : "ok")),
            "next": .string(next.map { String($0) } ?? "")
        ]
        var value = header
        value["items"] = .array(rows)
        value["summary"] = .array([.object(header)])
        return .object(value)
    }

    func collections() async throws -> CJ {
        let data = try await page(["collections"],start:offset(),limit:100)
        let rows = try data.rows.map { row -> CJ in
            let item = try library.validate(row,kind:"collection")
            let key = try ZoteroLibrary.key(item["key"]?.stringValue)
            return .object(["id":.string(key),"title":.string(try item.field("name")),
                            "parent":.string(item["parentCollection"]?.text ?? ""),
                            "link":.string(library.source(key,collection:true))])
        }
        return result(rows,next:data.next)
    }

    func query(doi: String?, collection: String, text: String, tag: String, start: Int, limit: Int) async throws -> Page {
        var params = ["itemType":Self.books,"sort":"dateAdded","direction":"desc"]
        let prefix = collection.isEmpty ? [] : ["collections",try ZoteroLibrary.key(collection)]
        if let doi {
            guard text.isEmpty else { throw ComponentAdapterError.invalid }
            // Web API quicksearch does not reliably cover DOI. Compare the
            // normalized field locally, never a match in somebody's full text.
            guard ZoteroLibrary.doi(doi) == doi else { throw ComponentAdapterError.invalid }
        } else if !text.isEmpty {
            params["q"] = text
        }
        if !tag.isEmpty {
            guard !tag.contains("||"), !tag.contains("\\") else { throw ComponentAdapterError.invalid }
            params["tag"] = tag.hasPrefix("-") ? "\\" + tag : tag
        }
        let data = try await page(prefix + ["items","top"],query:params,start:start,limit:limit)
        let rows = try data.rows.compactMap { row -> CJ? in
            let item = try library.validate(row)
            if !collection.isEmpty, item["collections"]?.strings.contains(collection) != true {
                throw ComponentAdapterError.denied
            }
            if let doi, ZoteroLibrary.doi(item["DOI"]?.text ?? "") != doi { return nil }
            return item
        }
        return Page(rows:rows,version:data.version,next:data.next)
    }

    func lookup(doi: String?, collection: String = "", text: String = "", tag: String = "",
                start: Int = 0, widget: Bool = false) async throws -> Page {
        guard let doi else {
            return try await query(doi:nil,collection:collection,text:text,tag:tag,start:start,limit:widget ? 5 : 20)
        }
        var rows = [CJ](), version: Int?, offset = start
        for _ in 0..<10 {
            let data = try await query(doi:doi,collection:collection,text:text,tag:tag,start:offset,limit:100)
            guard version == nil || version == data.version else { throw ComponentAdapterError.conflict }
            version = data.version
            rows += data.rows
            if data.next == nil || rows.count >= 20 { return Page(rows:rows,version:data.version,next:data.next) }
            offset = data.next ?? 0
        }
        guard let version else { throw ComponentAdapterError.invalid }
        return Page(rows:rows,version:version,next:offset)
    }

    func search(widget: Bool) async throws -> CJ {
        if widget, input.objectValue?.keys.contains(where: { $0 != "resource" }) == true { throw ComponentAdapterError.denied }
        let field = try value("doi")
        let doi = ZoteroLibrary.doi(field)
        guard field.isEmpty || doi != nil else { throw ComponentAdapterError.invalid }
        let data = try await lookup(doi:doi,collection:value("collection"),text:value("search"),tag:value("tag"),
                                    start:offset(),widget:widget)
        let items = try data.rows.map { row -> CJ in
            let metadata = try library.metadata(row)
            guard widget else { return metadata }
            return .object(metadata.objectValue?.filter { ["id","title","added","link"].contains($0.key) } ?? [:])
        }
        return result(items,next:data.next)
    }

    func fetch(_ key: String, style: String? = nil) async throws -> CJ {
        var params = [String:String]()
        if let style {
            guard ["apa","chicago-note-bibliography","modern-language-association","ieee","vancouver",
                   "bibtex","ris"].contains(style) else { throw ComponentAdapterError.invalid }
            if ["bibtex","ris"].contains(style) { params["include"] = "data," + style }
            else { params = ["include":"data,bib","style":style,"linkwrap":"0"] }
        }
        // Filter at the service too. A guessed note/attachment key must not
        // fetch note bodies through the plain bibliography read grant.
        params["itemKey"] = try ZoteroLibrary.key(key)
        params["itemType"] = Self.books
        let result = try await page(["items","top"],query:params,start:0,limit:1)
        guard result.next == nil, let item = result.rows.first else { throw ComponentAdapterError.unavailable }
        _ = try library.validate(item,expected:key)
        return item
    }

    func cite() async throws -> CJ {
        let key = try ZoteroLibrary.key(input["id"]?.stringValue)
        let style = try value("style")
        let row = try await fetch(key,style:style)
        let data = try library.validate(row,expected:key)
        var fields = try library.metadata(data).objectValue ?? [:]
        let raw = ["bibtex","ris"].contains(style)
        let text = try row.field(raw ? style : "bib")
        let citation = raw ? text : try ZoteroLibrary.plain(text)
        guard !citation.isEmpty, citation.utf8.count <= 32768 else { throw ComponentAdapterError.limit }
        fields["citation"] = .string(citation)
        fields["style"] = .string(style)
        return result([.object(fields)])
    }

    func children(notes: Bool) async throws -> CJ {
        let key = try ZoteroLibrary.key(input["id"]?.stringValue)
        _ = try await fetch(key)
        let kind = notes ? "note" : "attachment"
        let data = try await page(["items",key,"children"],query:["itemType":kind],start:offset(),limit:10)
        let rows = try data.rows.map { row -> CJ in
            let item = try library.validate(row,kind:kind)
            guard item["parentItem"] == .string(key) else { throw ComponentAdapterError.denied }
            let id = try ZoteroLibrary.key(item["key"]?.stringValue)
            let detail = notes ? try ZoteroLibrary.plain(item["note"]?.text ?? "") : item["contentType"]?.text ?? ""
            return .object(["id":.string(id),"title":.string(item["title"]?.text ?? ""),
                            "detail":.string(detail),"updated":.string(try item.field("dateModified")),
                            "link":.string(library.source(id))])
        }
        return result(rows,next:data.next)
    }
}
