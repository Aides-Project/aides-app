import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GitHubInspectionHTTPTests {
    @Test func onlySelectedGitHubReadsExposeTypedProviderFailures() async throws {
        let url = try #require(URL(string:"https://api.github.com/repos/example/project/issues/8/comments"))
        let request = URLRequest(url:url)
        let cases: [(Int,[String:String],GitHubReadFailure)] = [
            (401,[:],.expired), (403,[:],.denied), (403,["Retry-After":"100"],.limit),
            (403,["x-ratelimit-remaining":"0"],.limit), (404,[:],.missing), (429,[:],.limit),
            (503,[:],.unavailable), (400,[:],.failed)
        ]
        for (status, headers, expected) in cases {
            var client = ComponentAdapterHost()
            client.githubInspection = true
            client.resource = .object(["origin":.string("https://api.github.com")])
            client.check = { _ in }
            client.transport = { value in
                #expect(value.value(forHTTPHeaderField:"User-Agent") == "Aides")
                #expect(value.value(forHTTPHeaderField:"Accept") == "application/vnd.github+json")
                #expect(value.value(forHTTPHeaderField:"X-GitHub-Api-Version") == "2026-03-10")
                return (Data("private error body".utf8), try #require(HTTPURLResponse(
                    url:url, statusCode:status, httpVersion:nil, headerFields:headers)))
            }
            await #expect(throws:expected) { try await client.deliver(request,write:false) }
            client.githubInspection = false
            await #expect(throws:ComponentAdapterError.self) { try await client.deliver(request,write:false) }
            client.githubInspection = true
            client.check = { _ in throw ComponentAdapterError.denied }
            await #expect(throws:ComponentAdapterError.denied) { try await client.deliver(request,write:false) }
        }
    }
}
