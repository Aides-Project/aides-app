import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum JiraFixture {
    static let cloud = "12345678-9abc-4def-8877-123456789012"
    static let other = "87654321-9abc-4def-8877-123456789012"
    static let subject = "711:reader"
    static let resource = "jira." + cloud + ".10"
    static let scopes: Set<String> = ["read","write","users"]

    static func scope(_ op: String = "issues", _ values: [String:String] = [:], caller: String = "view",
                      resource: String = resource, grants: Set<String> = scopes) throws -> JiraScope {
        var input = values.mapValues(CJ.string)
        if input["resource"] == nil { input["resource"] = .string(resource) }
        return try JiraScope(op,input:.object(input),selector:resource,
            settings:.object(["resources":.array([.string(resource)])]),caller:caller,scopes:grants,
            subject:subject,binding:"one-install")
    }

    static func site(_ id: String = cloud, url: String = "https://work.atlassian.net",
                     scopes: [String] = Array(JiraScope.grants.values)) -> CJ {
        .object(["id":.string(id),"url":.string(url),"scopes":.array(scopes.map(CJ.string))])
    }
    static let project = CJ.object(["name":.string("Project"),"key":.string("TEST"),"id":.string("10")])
}

struct GroupS03cScopeTests {
    typealias F = JiraFixture

    @Test func tenantsAndPurposes() throws {
        let a = try F.scope(), b = try F.scope(resource:"jira." + F.other + ".10")
        #expect(try a.version([.string("100")]) != b.version([.string("100")]))
        #expect(a.base != b.base)
        #expect(JiraScope.routes.count == 13)
        #expect(JiraScope.routes.allSatisfy { $0.uses == [.display] && $0.methods == ["oauth"] })
        #expect(try F.scope(caller:"widget",grants:["read"]).widget)
        #expect(throws:ComponentAdapterError.denied) { try F.scope(caller:"agent") }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("types",caller:"widget") }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("issues",["resource":b.resource]) }
        #expect(throws:ComponentAdapterError.denied) { try F.scope(resource:"jira.evil.10") }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("members",["id":"3","query":"Sam"],grants:["read"]) }
        #expect(throws:ComponentAdapterError.invalid) { try F.scope("detail",["id":"../3"]) }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("issues",["jql":"project=3"]) }
        #expect(throws:ComponentAdapterError.denied) { try F.scope(grants:["read","confluence"]) }
    }

    @Test func siteIdentityAndProducts() throws {
        let scope = try F.scope()
        let wiki = F.site(scopes:["read:confluence-content.all"])
        let good = try JiraSite(scope:scope,resources:.array([wiki,F.site()]),project:F.project)
        #expect(good.url == "https://work.atlassian.net")
        for rows in [[wiki],[F.site(F.other)],[F.site(),F.site()],[F.site(url:"https://work.atlassian.net.evil.invalid")]] {
            #expect(throws:ComponentAdapterError.denied) {
                try JiraSite(scope:scope,resources:.array(rows),project:F.project)
            }
        }
        #expect(throws:ComponentAdapterError.denied) {
            try JiraSite(scope:scope,resources:.array([F.site()]),project:.object(["id":.string("20")]))
        }
    }
}
