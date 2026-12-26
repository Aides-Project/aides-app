import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum BloggerFixture {
    static let blog: CJ = .object(["id":.string("14"),"name":.string("News"),"url":.string("https://site.example/")])
    static let blogs: CJ = .object(["items":.array([blog,.object([
        "id":.string("22"),"name":.string("News"),"url":.string("https://other.example/")])])])

    static func pair(_ role: String = "ADMIN") -> CJ {
        .object(["blog":blog,"blog_user_info":.object(["blogId":.string("14"),"userId":.string("012"),"role":.string(role)])])
    }

    static func response(_ value: CJ, status: Int = 200) throws -> ServiceResponse {
        ServiceResponse(status:status,headers:["content-type":"application/json; charset=UTF-8","etag":"\"abc\""],
                        body:try JSONEncoder().encode(value))
    }

    static var post: [String:CJ] {
        ["blog":.object(["id":.string("14")]),"id":.string("89"),"title":.string("Brief"),
         "status":.string("DRAFT"),"author":.object(["id":.string("012")]),
         "updated":.string("2026-11-02T12:13:14-08:00"),"labels":.array([.string("Note"),.string("草稿")]),
         "content":.string("<p>1 &amp; 2<br />&lt;script&gt;alert(1)&lt;/script&gt;</p>")]
    }
}

struct GroupS08ReadTests {
    typealias F = BloggerFixture

    func api(_ operation: String = "posts", fields: [String:CJ] = [:], role: String = "ADMIN",
             result: @escaping @Sendable ([String],[String:String]) throws -> CJ) throws -> BloggerAPI {
        let input = operation == "blogs" ? [:] : fields.merging(["resource":CJ.string("14")]) { _,b in b }
        return try BloggerAPI(intent:GroupS08IntentTests.intent(operation,input,scopes:["read"])) { command,path,query,headers in
            guard case .get = command, headers.isEmpty else { throw ComponentAdapterError.denied }
            if path == BloggerAPI.blogs { return try F.response(F.blogs) }
            if path == BloggerAPI.blogs + ["14"] { return try F.response(F.pair(role)) }
            guard path.starts(with:["blogger","v3","blogs","14","posts"]) else { throw ComponentAdapterError.denied }
            let args = Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") })
            return try F.response(result(path,args))
        }
    }

    @Test func discoveryAndSameName() async throws {
        let blogs = try await api("blogs") { _,_ in throw ComponentAdapterError.failed }.read()
        #expect(blogs["items"]?.list.map { $0["resource"]?.text } == ["14","22"])
        let empty = try await api { _,_ in .object([:]) }.read()
        #expect(empty["status"] == .string("empty"))
        #expect(empty["domain"] == .string("site.example"))
    }

    @Test func pagingRemainsScoped() async throws {
        let result = try await api(fields:["page":.string("2"),"label":.string("Note")]) { _,args in
            #expect(args["status"] == "DRAFT" && args["view"] == "ADMIN")
            #expect(args["fetchBodies"] == "false" && args["labels"] == "Note")
            if args["pageToken"] == nil {
                return .object(["items":.array([.object(F.post)]),"nextPageToken":.string("opaque+/=")])
            }
            #expect(args["pageToken"] == "opaque+/=")
            var second = F.post
            second["id"] = .string("91")
            return .object(["items":.array([.object(second)])])
        }.read()
        #expect(result["items"]?.list.first?["id"] == .string("91"))
        #expect(result["items"]?.list.first?["body"] == nil)
        #expect(result["next"] == nil)
        await #expect(throws:ServiceTransportError.pagination) {
            try await api(fields:["page":.string("2")]) { _,_ in .object(["nextPageToken":.string("repeat")]) }.read()
        }
        await #expect(throws:ComponentAdapterError.invalid) {
            try await api { _,_ in .object(["nextPageToken":.string("https://untrusted.example")]) }.read()
        }
        await #expect(throws:ComponentAdapterError.conflict) {
            try await api { _,_ in
                var item = F.post
                item["blog"] = .object(["id":.string("22")])
                return .object(["items":.array([.object(item)])])
            }.read()
        }
    }

    @Test func queueHasOnlyCounts() async throws {
        let result = try await api("queue") { _,args in
            #expect(args["fields"] == "nextPageToken,items(blog(id),id,status)")
            var item = F.post
            item["status"] = .string(args["status"] ?? "LIVE")
            return .object(["items":.array([.object(item)])])
        }.read()
        let fields = try #require(result.objectValue)
        #expect(Set(fields.keys) == ["source","status","asOf","resource","drafts","scheduled"])
        #expect(result["drafts"] == .int(1) && result["scheduled"] == .int(1))
        #expect(result["source"] == .string("blogger") && result["resource"] == .string("14"))
        #expect(result["status"] == .string("ok"))
    }

    @Test func authorQueueChecksEveryUnpublishedPost() async throws {
        let own = try await api("queue", role:"AUTHOR") { _,args in
            #expect(args["view"] == "AUTHOR")
            #expect(args["fields"] == "nextPageToken,items(blog(id),id,status,author(id))")
            #expect(args["fetchBodies"] == "false" && args["fetchImages"] == "false")
            let row: CJ = .object(["blog":.object(["id":.string("14")]),"id":.string("89"),
                                   "author":.object(["id":.string("012")]),
                                   "status":.string(args["status"] ?? "")])
            return .object(["items":.array([row])])
        }.read()
        #expect(own["drafts"] == .int(1) && own["scheduled"] == .int(1))
        #expect(own["author"] == nil && own["items"] == nil)
        for state in ["DRAFT","SCHEDULED"] {
            for author in [nil, "009", "12"] as [String?] {
                await #expect(throws:ComponentAdapterError.invalid) {
                    try await api("queue", role:"AUTHOR") { _,args in
                        if args["status"] != state { return .object([:]) }
                        if args["pageToken"] == nil {
                            var row = F.post
                            row["status"] = .string(state)
                            return .object(["items":.array([.object(row)]),"nextPageToken":.string("next")])
                        }
                        var row = F.post
                        row["id"] = .string("90")
                        row["status"] = .string(state)
                        row["author"] = author.map { .object(["id":.string($0)]) }
                        return .object(["items":.array([.object(row)])])
                    }.read()
                }
            }
        }
    }

    @Test func zeroAndTruncatedQueuesRemainTopLevel() async throws {
        let empty = try await api("queue") { _,_ in .object([:]) }.read()
        #expect(empty["drafts"] == .int(0) && empty["scheduled"] == .int(0))
        #expect(empty["status"] == .string("ok") && empty["items"] == nil)
        let partial = try await api("queue") { _,args in
            guard args["status"] == "DRAFT" else { return .object([:]) }
            let next = String((Int(args["pageToken"] ?? "") ?? 0) + 1)
            let row: CJ = .object(["blog":.object(["id":.string("14")]),"id":.string(next),"status":.string("DRAFT")])
            return .object(["items":.array([row]),"nextPageToken":.string(next)])
        }.read()
        #expect(partial["drafts"] == .int(10) && partial["scheduled"] == .int(0))
        #expect(partial["status"] == .string("partial") && partial["items"] == nil)
    }

    @Test func onlyLosslessOwnDraftMayChange() async throws {
        let site = try BloggerSite(F.pair(),selected:BloggerBlog(F.blog))
        let own = try BloggerPost(.object(F.post),site:site,detail:true)
        #expect(own.editable && own.body == GroupS08IntentTests.draft["body"]?.text)
        var rich = F.post
        rich["content"] = .string("<img src='https://untrusted.example'>")
        let read = try BloggerPost(.object(rich),site:site,detail:true)
        #expect(!read.editable)
        var other = F.post
        other["author"] = .object(["id":.string("533")])
        #expect(try !BloggerPost(.object(other),site:site,detail:true).editable)
        var link = F.post
        link["status"] = .string("LIVE")
        link["url"] = .string("https://site.example@other.example/2024/11/news.html")
        #expect(try BloggerPost(.object(link),site:site,detail:true).link == nil)
        link["url"] = .string("https://site.example/2024/11/news.html")
        #expect(try BloggerPost(.object(link),site:site,detail:true).link == link["url"]?.text)
    }

    @Test func serviceErrorsAndStrictDecode() throws {
        for status in [401,403,429,503] {
            #expect(throws: status < 429 ? ComponentAdapterError.denied : .unavailable) {
                try BloggerAPI.decode(F.response(.object([:]),status:status))
            }
        }
        let malformed = ServiceResponse(status:200,headers:["content-type":"application/json"],
                                        body:Data(#"{"id":"14","id":"22"}"#.utf8))
        #expect(throws:ComponentAdapterError.invalid) { try BloggerAPI.decode(malformed) }
    }
}

extension GroupS08ReadTests {
    @Test func legacyRoleEvidenceAndInvalidDates() throws {
        let blog = try BloggerBlog(F.blog)
        func access(_ admin: Bool) throws -> BloggerSite {
            let info: CJ = .object(["blogId":.string(blog.id),"userId":.string("012"),"hasAdminAccess":.bool(admin)])
            return try BloggerSite(.object(["blog":F.blog,"blog_user_info":info]),selected:blog)
        }
        let reader = try access(false)
        #expect(!reader.writable)
        #expect(throws:ComponentAdapterError.invalid) { try BloggerPost(.object(F.post),site:reader,detail:true) }
        let admin = try access(true)
        #expect(admin.role == "ADMIN")
        var post = F.post
        post["updated"] = .string("2026-11-02T12:13:14-08:00\nForged")
        #expect(throws:ComponentAdapterError.invalid) { try BloggerPost(.object(post),site:admin,detail:true) }
        post = F.post
        post["status"] = .string("LIVE")
        post["url"] = .string("https://site.example/2026/10/title%2Fmalformed.html")
        #expect(try BloggerPost(.object(post),site:admin,detail:true).link == nil)
    }
}
