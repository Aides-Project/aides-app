import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentGitHubPullsTests {
    private func json(_ value: String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self, from:Data(value.utf8))
    }

    private func page(independent: Bool = true) throws -> ComponentPage {
        var content = try json(#"""
        {"title":"@l10n:title","presentationVersion":4,"layout":[{"type":"text","text":"@l10n:title"}],
         "dataSources":[{"id":"pulls","operation":"open-pulls"}],
         "actions":[{"id":"inspect","operation":"inspect","input":{"number":"$row.number","sha":"$row.sha","headSource":"$row.headSource"}},
                    {"id":"post","operation":"post","input":{"body":"$state.body"}}]}
        """#)
        var labels: [String:ComponentJSON] = ["title":.string("Pull requests")]
        if independent {
            for (key,cases) in ComponentMessages.githubLabels {
                for value in cases { labels["ui." + key + "." + value] = .string("Label " + value) }
            }
        } else {
            let actions = content.items("actions").map { $0.updating("input",$0["input"]?.updating("headSource",nil)) }
            content = content.updating("actions",.array(actions))
        }
        return try ComponentPage(content,tables:["en":.object(labels)],preferences:["en"])
    }

    @Test func permissionsStayIndependentAcrossServerAndPackageVersions() throws {
        let package = try json(#"""
        {"id":"installed","manifest":{"id":"github"},
         "connectors":{"repository":{"connections":[{"id":"account","origin":"https://api.github.com"}]}}}
        """#)
        let grant = try json(#"""
        {"kind":"connector","entry":"repository","id":"grant","area":"area","version":2,
         "installation":"installed","enabled":true,"resources":["example/demo"]}
        """#)
        let view = try json(#"""
        {"kind":"view","entry":"pulls","connector":"grant","area":"area","connectorVersion":2,
         "installation":"installed","enabled":true,"configuration":{"resource":"example/demo"}}
        """#)
        let postControls = try json(#"""
        [{"type":"input","id":"body"},{"type":"button","action":"post"},{"type":"result","action":"post"}]
        """#).arrayValue ?? []
        let inspect = try json(#"{"type":"button","action":"inspect"}"#)
        let modern = try page(), legacy = try page(independent:false)
        for index in 0..<16 {
            let inspectGrant = index & 1 != 0, checks = index & 2 != 0, comments = index & 4 != 0, write = index & 8 != 0
            let operations = ["inspect","checks","comments","post"].enumerated().compactMap { n,op in
                index & (1 << n) == 0 ? nil : ComponentJSON.string(op)
            }
            let saved = grant.updating("operations",.array(operations))
            let projected = saved.updating("availableOperations",.array(operations))
            for (page,connector,detail,post) in [
                (modern,projected,inspectGrant && (checks || comments),write),
                (modern,saved,inspectGrant && checks && comments,false),
                (legacy,projected,inspectGrant && checks && comments,write),
                (legacy,saved,inspectGrant && checks && comments,write),
                (modern,projected.updating("availableOperations",.array([.string("inspect")])),false,false),
                (modern,projected.updating("availableOperations",.array([.string("inspect"),.string("checks"),.string("post")])),
                 inspectGrant && checks,write),
                (modern,projected.updating("availableOperations",.array([])),false,false)
            ] {
                let access = try #require(GitHubPulls(page:page,package:package,view:view,grant:connector))
                #expect(access.shows(inspect) == detail)
                #expect(access.allows("inspect") == detail)
                #expect(access.allows("post") == post)
                for node in postControls { #expect(access.shows(node) == post) }
            }
        }
        let full = grant.updating("operations",.array([.string("inspect"),.string("checks"),.string("post")]))
            .updating("availableOperations",.array([.string("inspect"),.string("checks"),.string("post")]))
        for stale in [full.updating("area",.string("other")),full.updating("installation",.string("other")),
                      full.updating("enabled",.bool(false)),full.updating("version",.number(3)),
                      full.updating("resources",.array([])),full.updating("id",.string("another")),nil] {
            let closed = try #require(GitHubPulls(page:modern,package:package,view:view,grant:stale))
            #expect(!closed.canInspect && !closed.canPost)
        }
        #expect(GitHubPulls(page:modern,package:package,view:view.updating("entry",.string("other")),grant:full) == nil)
        #expect(GitHubPulls(page:modern,package:package.updating("manifest",nil),view:view,grant:full) == nil)
    }

    @Test func statusKeysAreFiniteAndNeverTakenFromRemoteData() throws {
        let copy = try page().copy
        let response = try json(#"""
        {"checksStatus":"patChecks","commentsStatus":"ok","partial":true,"items":[
          {"kind":"Checks","name":"","detail":"patChecks"},
          {"kind":"Comment","name":"denied","detail":"@l10n:ui.status.expired"},
          {"kind":"Check","name":"ui.status.failed","detail":"limit"}]}
        """#)
        let discussion = GitHubPullSection(.comments,result:response,copy:copy)
        #expect(discussion.title == "Label Comments" && discussion.notice == nil)
        #expect(discussion.rows.first?.text("detail") == "@l10n:ui.status.expired")
        #expect(discussion.rows.first?.text("name") == "denied")
        for code in ["empty","forkEmpty","partial","denied","patChecks","expired","missing","limit","unavailable","failed"] {
            let section = GitHubPullSection(.checks,result:response.updating("checksStatus",.string(code)),copy:copy)
            #expect(section.title == "Label Checks")
            #expect(section.notice == "Label " + code)
            #expect(section.warning == !["empty","forkEmpty"].contains(code))
            #expect(section.rows.first?.text("detail") == "limit")
            #expect(section.rows.first?.text("name") == "ui.status.failed")
        }
        let denied = response.updating("checksStatus",.string("ok")).updating("commentsStatus",.string("denied"))
        #expect(GitHubPullSection(.checks,result:denied,copy:copy).notice == nil)
        #expect(GitHubPullSection(.comments,result:denied,copy:copy).notice == "Label denied")
        let old = response.updating("checksStatus",nil)
        #expect(GitHubPullSection(.checks,result:old,copy:copy).notice == "Label patChecks")
        for bad in ["unexpected","listPartial","@l10n:title"] {
            let section = GitHubPullSection(.comments,result:response.updating("commentsStatus",.string(bad)),copy:copy)
            #expect(section.notice == "Label failed")
        }
    }
}
