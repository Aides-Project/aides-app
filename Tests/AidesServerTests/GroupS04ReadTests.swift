import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension ConfluenceFixture {
    static let range = ConfluenceAPI.Space(site:"https://team.atlassian.net",key:"TEST",name:"Review")
    static let access = CJ.object(["id":.string(site),"url":.string(range.site),
        "scopes":.array(ConfluenceScope.permissions.values.map(CJ.string))])
    static let hierarchy = CJ.object(["results":.array([.object(["id":.string("33"),"type":.string("page")])])])
    static func page(_ id: String = "44", state: String = "current", version: Int = 2, body: String = "Decision",
                     parent: String = "33", title: String = "Review", space: String = "22") throws -> CJ {
        .object(["id":.string(id),"title":.string(title),"spaceId":.string(space),"authorId":.string("user:123"),
            "status":.string(state),"parentId":id == "33" ? .null : .string(parent),
            "version":.object(["number":.int(version),"createdAt":.string("2026-08-01T12:00:00.000Z")]),
            "body":.object(["atlas_doc_format":try ConfluenceDocument.body(body)])])
    }

    static func discovery(_ path: [String], user: String = "user:123", sites: [CJ] = [access]) throws -> CJ {
        if path == ["me"] { return .object(["account_id":.string(user)]) }
        if path == ["oauth","token","accessible-resources"] { return .array(sites) }
        if path.suffix(2) == ["spaces","22"] {
            return .object(["id":.string("22"),"name":.string("Review"),"key":.string("TEST"),"status":.string("current")])
        }
        if path.suffix(2) == ["pages","33"] { return try page("33") }
        throw ComponentAdapterError.invalid
    }

    static func hits(_ ids: [String], next: String? = nil) -> CJ {
        let list: [CJ] = ids.map { .object(["id":.string($0),"type":.string("page"),
                                             "status":.string("current"),"title":.string("Hidden")]) }
        return .object(["size":.int(list.count),"results":.array(list),
                        "_links":.object(next.map { ["next":.string($0)] } ?? [:])])
    }
}

struct GroupS04ReadTests {
    typealias F = ConfluenceFixture

    @Test func jiraAndSiteGrantsAreIndependent() async throws {
        let scope = try F.scope("recent")
        let jira = CJ.object(["id":.string(F.site),"scopes":.array([.string("read:jira-work")])])
        let api = ConfluenceAPI(scope:scope) { _,path,_ in try F.discovery(path,sites:[jira,F.access]) }
        #expect(try await api.authorize() == F.range)
        for (user,sites) in [("other",[F.access]),("user:123",[jira]),("user:123",[F.access,F.access])] {
            let denied = ConfluenceAPI(scope:scope) { _,path,_ in try F.discovery(path,user:user,sites:sites) }
            await #expect(throws:ComponentAdapterError.denied) { try await denied.authorize() }
        }
    }

    @Test func noSearchTitleLeaksAfterMoveOrRestriction() async throws {
        let api = ConfluenceAPI(scope:try F.scope("search",["query":"decision"])) { command,path,query in
            guard case .get = command else { throw ComponentAdapterError.invalid }
            if path.last == "search" {
                #expect(query.first?.value == #"type = page AND space = "TEST" AND (id = 33 OR ancestor = 33) AND text ~ "decision" ORDER BY lastmodified DESC"#)
                return F.hits(["44","45","46","47"])
            }
            if path.last == "ancestors" { return F.hierarchy }
            switch path.last {
            case "44": return try F.page()
            case "45": return try F.page("45",parent:"99",title:"Hidden")
            case "46": return try F.page("46",title:"Hidden",space:"23")
            case "47": throw ComponentAdapterError.denied
            default: throw ComponentAdapterError.invalid
            }
        }
        let output = try await api.listing(F.range)
        #expect(output["status"] == .string("partial") && output["items"]?.list.count == 1)
        #expect(!String(describing:output).contains("Hidden"))
    }

    @Test func cursorCannotChangeURLAndCannotLoop() async throws {
        for link in ["/rest/api/content/search?cursor=x","https://bad.invalid/?cursor=x"] {
            let api = ConfluenceAPI(scope:try F.scope("recent",["page":"2"])) { _,_,_ in F.hits([],next:link) }
            await #expect(throws:ServiceTransportError.pagination) { try await api.listing(F.range) }
        }
        let empty = ConfluenceAPI(scope:try F.scope("recent")) { _,_,_ in F.hits([]) }
        #expect(try await empty.listing(F.range)["status"] == .string("empty"))
    }

    @Test func paragraphCitationsAndDiff() async throws {
        let api = ConfluenceAPI(scope:try F.scope("diff",["id":"44","version":"1"])) { _,path,query in
            if path.last == "ancestors" { return F.hierarchy }
            if query.contains(.init(name:"version",value:"1")) { return try F.page(state:"historical",version:1,body:"Draft") }
            return try F.page()
        }
        let first = try #require(await api.detail(F.range)["items"]?.list.first)
        #expect(first["changes"] == .string("− ¶1 Draft\n+ ¶1 Decision"))
        #expect(first["citation"]?.text.contains("Review [TEST] · Review · v2 · ¶1") == true)
        #expect(first["paragraphs"] == .string("¶1 Decision"))
        let unknown = try ConfluenceDocument(#"{"type":"doc","version":1,"content":[{"type":"extension","attrs":{"secret":"hidden"},"content":[{"type":"text","text":"hidden"}]}]}"#)
        #expect(unknown.plain == "[…]" && !unknown.editable)
        #expect(throws:ComponentAdapterError.conflict) { try ConfluenceDocument.body("append",appendTo:unknown) }
    }
}
