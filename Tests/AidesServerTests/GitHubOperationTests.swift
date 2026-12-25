import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GitHubOperationTests {
    private let head = String(repeating:"a",count:40)

    @Test func narrowOperationsAndFixedEndpoints() throws {
        let allowed: [String:CJ] = ["resource":.string("org/repo"),"page":.int(1),"per_page":.int(10),"sha":.string(head)]
        let check = try GitHubOperation.checks.request(.object(allowed))
        #expect(check.path == ["repos","org","repo","commits",head,"check-runs"])
        #expect(check.query.map(\.name) == ["page","per_page"])
        for (key,value) in [("sha",CJ.string("main")),("page",.int(4)),("resource",.string("org/..")),
                            ("resource",.string("org/x%2fother")),("resource",.string("org/name?ref=x"))] {
            var changed = allowed
            changed[key] = value
            #expect(throws:(any Error).self) { try GitHubOperation.checks.request(.object(changed)) }
        }
        #expect(GitHubOperation.inspect.permits(["checks.read"]))
        #expect(GitHubOperation.inspect.permits(["pulls.read"]))
        #expect(!GitHubOperation.comments.permits(["checks.read"]))
        #expect(!GitHubOperation.post.permits(["pulls.read"]))
        #expect(!GitHubOperation.checks.permits(["pulls.read","pulls.write"]))
    }

    @Test func commentDecisionPinsActorRepositoryPullHeadAndText() throws {
        func review(headVersion:String? = nil, text:String = "ok", user:Int = 1, repository:Int = 2, pull:Int = 3) throws -> GitHubCommentReview {
            let input = CJ.object(["number":.int(4),"body":.string(text),"resource":.string("org/repo"),
                                   "sha":.string(headVersion ?? head)])
            let login = CJ.object(["id":.int(user),"login":.string("tester")])
            let repo = CJ.object(["id":.int(repository),"owner":.object(["id":.int(5)]),"full_name":.string("org/repo")])
            let pr = CJ.object(["id":.int(pull),"number":.int(4),"state":.string("open"),"base":.object(["repo":repo]),
                                "head":.object(["sha":.string(headVersion ?? head)])])
            return try GitHubCommentReview(input:input,user:login,pull:pr,requireHead:true)
        }
        let current = try review()
        let moved = try review(headVersion:String(repeating:"b",count:40))
        #expect(current.key == moved.key)
        for alternate in try [moved,review(text:"ok "),review(user:10),review(repository:20),review(pull:30)] {
            #expect(current.stamp != alternate.stamp)
        }
        for status in ["unknown","dispatching"] {
            let previous = [UUID():CJ.object(["status":.string(status),"githubComment":.string(current.key)])]
            #expect(throws:ComponentAdapterError.unknown) {
                try GitHubCommentReview.requireUnresolvedFree(moved.key,receipts:previous,excluding:UUID())
            }
        }
    }
}
