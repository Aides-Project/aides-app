import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension JiraFixture {
    static let account = CJ.object(["account_id":.string(subject)])
    static let access = CJ.array([site()])
    static func issue(_ changes: [String:CJ] = [:], id: String = "100") -> CJ {
        var fields: [String:CJ] = [
            "project":project,"summary":.string("Review"),"issuetype":.object(["id":.string("1"),"name":.string("Bug")]),
            "updated":.string("2026-12-01T08:00:00.123+0000"),"duedate":.string("2026-12-31"),
            "status":.object(["id":.string("1"),"name":.string("Open")]),
            "assignee":.object(["accountId":.string(subject),"emailAddress":.string("private"),"displayName":.string("Sam")])
        ]
        fields.merge(changes) { _,new in new }
        return .object(["id":.string(id),"key":.string("TEST-" + id),"fields":.object(fields)])
    }
    static func search(_ issue: CJ, next: String? = nil) -> CJ {
        var values: [String:CJ] = ["issues":.array([issue]),"isLast":.bool(next == nil)]
        if let next { values["nextPageToken"] = .string(next) }
        return .object(values)
    }
    static func api(_ scope: JiraScope,
                    run: @escaping @Sendable (ServiceCommand,[String],[String:String]) async throws -> CJ) -> JiraAPI {
        JiraAPI(scope:scope,now:Date(timeIntervalSince1970:1_798_000_000)) { command,path,query in
            if path == ["me"] { return account }
            if path == ["oauth","token","accessible-resources"] { return access }
            guard path.starts(with:scope.base) else { throw ComponentAdapterError.denied }
            let rest = Array(path.dropFirst(scope.base.count))
            if rest == ["project","10"] { return project }
            let params = Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") })
            return try await run(command,rest,params)
        }
    }
}

struct GroupS03cReadTests {
    typealias F = JiraFixture

    @Test func rejectUnauthorizedSiteBeforeProject() async throws {
        let api = try JiraAPI(scope:F.scope(),now:.now) { _,path,_ in
            if path == ["me"] { return F.account }
            #expect(path == ["oauth","token","accessible-resources"])
            return .array([F.site(F.other)])
        }
        await #expect(throws:ComponentAdapterError.denied) { try await api.authorize() }
    }

    @Test func boundedSearchAndWidgetProjection() async throws {
        let scope = try F.scope("issues",["page":"2","period":"all","through":"2026-12-31"],caller:"widget")
        let api = F.api(scope) { command,path,query in
            guard case .get = command else { throw ComponentAdapterError.denied }
            #expect(path == ["search","jql"])
            #expect(query["jql"] == "project = 10 AND statusCategory != Done AND duedate <= \"2026-12-31\" ORDER BY duedate ASC, key ASC")
            if let next = query["nextPageToken"] {
                #expect(next == "token+value")
                return F.search(F.issue(id:"101"))
            }
            return F.search(F.issue(),next:"token+value")
        }
        let result = try await api.issues(api.authorize())
        let row = try #require(result["items"]?.list.first)
        #expect(row["link"] == .string("https://work.atlassian.net/browse/TEST-101"))
        #expect(row["dueKind"] == .string("day"))
        #expect(row["state"] == .string("Open"))
        #expect(row["member"] == nil && row["version"] == nil && row["assignee"] == nil)
    }

    @Test func denyUnselectedAndCyclicResults() async throws {
        let scope = try F.scope("issues",["page":"2"])
        let api = F.api(scope) { _,_,query in
            F.search(F.issue(id:query["nextPageToken"] == nil ? "100" : "101"),next:"cycle")
        }
        let site = try await api.authorize()
        await #expect(throws:ServiceTransportError.pagination) { try await api.issues(site) }
        let wrong = F.api(scope) { _,path,_ in
            #expect(path == ["search","jql"])
            return F.search(F.issue(["project":.object(["id":.string("11")])]))
        }
        await #expect(throws:ComponentAdapterError.denied) { try await wrong.issue("100",site:site) }
        #expect(throws:ComponentAdapterError.invalid) { try F.scope("issues",["member":"a\" OR project = 9"]) }
    }

    @Test func visibleFieldsAndDeadline() async throws {
        let scope = try F.scope("detail",["id":"100"])
        let api = F.api(scope) { _,path,query in
            if path == ["search","jql"] {
                #expect(query["reconcileIssues"] == "100")
                return F.search(F.issue())
            }
            #expect(path == ["issue","100"])
            return F.issue(["duedate":.null])
        }
        let site = try await api.authorize()
        let result = try await api.issue("100",site:site)
        #expect(result.row["dueKind"] == .string("none"))
        #expect(result.row["member"] == .string(F.subject))
        #expect(result.row["assignee"] == nil)
        var hidden = F.issue()["fields"]?.objectValue ?? [:]
        hidden["duedate"] = nil
        let issue = CJ.object(["fields":.object(hidden),"key":.string("TEST-100"),"id":.string("100")])
        #expect(try JiraIssue(issue,scope:scope,site:site).row["dueKind"] == .string("hidden"))
    }
}
