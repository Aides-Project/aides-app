import AidesCore
import Foundation
import NIOHTTP1
import Testing
@testable import AidesServer

struct EcoN12bTests {
    private static let item = """
        {"id":{"kind":"youtube#video","videoId":"Example0001"},
         "snippet":{"title":"Notes &amp; practice","channelId":"UC1234567890123456789012",
           "publishedAt":"2025-01-02T03:04:05Z","channelTitle":"Sample",
           "description":"ignored","thumbnails":{"default":{"url":"https://fixture.invalid"}}}}
        """
    private static let input: CJ = .object(["query": .string("C++ & 练习")])
    private static func response(_ body: String, status: Int = 200) -> ServiceResponse {
        .init(status: status, headers: ["content-type":"application/json; charset=UTF-8", "retry-after":"12"],
              body: Data(body.utf8))
    }

    private static func approval(project: String = "88001", repository: Int = 901,
                                 oauthReference: Int = 25, expiry: Date = .now.addingTimeInterval(300),
                                 audited: Bool = true, environment: TrustedOAuth.Environment = .testing,
                                 key: String = "fixture-only") throws -> YouTubeSearchApproval {
        let row = EcosystemGoogleOAuth.Registration(product: .youtube, agent: false, environment: .testing,
            repositoryID: 901, clientID: "88001-fixture.apps.googleusercontent.com", reference: 25,
            checks: [.publicClient,.loopbackPKCE,.identity,.refresh,.revocation,.distribution,.limitedUse,
                     .regionalAccess,.apiPermissions,.scopeMapping,.verifiedDeletion,.humanOnly],
            scopes: ["openid","https://www.googleapis.com/auth/youtube.readonly"])
        let review = YouTubeSearchApproval.Review(environment: environment, reference: 91,
            oauthReference: oauthReference, repositoryID: repository, projectNumber: project,
            keySHA256: ComponentAdapterHost.digest(Data(key.utf8)),
            checks: audited ? [.soleProject,.operatorCustody,.dataAPIOnly,.quotaAndAudit,.privacyAndBranding] : [],
            expires: expiry)
        return try YouTubeSearchApproval(review, environment: .testing,
            providers: EcosystemGoogleOAuth.profiles([row], environment: .testing))
    }

    @Test func onlyTheReviewedProjectAndCurrentKeyAreEligible() throws {
        #expect(throws: ComponentAdapterError.unavailable) { try Self.approval(project: "88002") }
        #expect(throws: ComponentAdapterError.unavailable) { try Self.approval(repository: 902) }
        #expect(throws: ComponentAdapterError.unavailable) { try Self.approval(oauthReference: 24) }
        #expect(throws: ComponentAdapterError.unavailable) { try Self.approval(expiry: .distantPast) }
        #expect(throws: ComponentAdapterError.unavailable) { try Self.approval(audited: false) }
        #expect(throws: ComponentAdapterError.unavailable) { try Self.approval(environment: .production) }
        let approval = try Self.approval()
        try approval.requireKey("fixture-only")
        #expect(throws: ComponentAdapterError.denied) { try approval.requireKey("personal") }
        #expect(throws: ComponentAdapterError.denied) {
            try approval.requireKey("fixture-only", now: .distantFuture)
        }
        let rotated = try Self.approval(key: "rotated")
        #expect(throws: ComponentAdapterError.denied) { try rotated.requireKey("fixture-only") }
        try rotated.requireKey("rotated")
    }

    @Test func hostKeyIsAddedOnlyToTheFixedSearchRequest() async throws {
        let route = try #require(EcoN12b.routes.first)
        #expect(EcoN12b.routes.count == 1)
        #expect(route.profile == "youtubepublic" && route.operation == "search" && route.action == "read")
        #expect(route.methods == ["token"] && route.scopes == ["search"])
        #expect(route.callers == ["view"] && route.uses == [.display])
        #expect(!route.requiresResource && route.inputs == ["query", "pageToken"])
        let source = try #require(ComponentServiceSource.source("youtubepublic"))
        #expect(source.origin == route.origin && source.method == "token")
        var fields: [String:CJ] = ["entry": .string(source.id), "declaration": .string(source.id),
            "origin": .string(source.origin), "method": .string(source.method), "name": .string("Fixture"),
            "subject": .id(UUID()), "privateNetwork": .bool(false), "permissions": .array([.string("search")])]
        for key in ["id", "installation", "owner", "generation", "workspace"] { fields[key] = .id(UUID()) }
        let account = try HostAccount.decode(.object(fields))
        let client = YouTubePublicSearch { path, parameters in
            guard case .official(let base) = route.endpoint else { throw ComponentAdapterError.denied }
            let endpoint = try ServiceEndpoint(official: base)
            var url = try endpoint.url(segments: path, query: parameters)
            #expect(url.host == "youtube.googleapis.com" && url.path == "/youtube/v3/search")
            #expect(parameters.map(\.name) == ["part","type","maxResults","q","fields"])
            #expect(parameters.compactMap(\.value).prefix(4) == ["snippet","video","10","C++ & 练习"])
            var headers: [String:String] = [:]
            // The ordinary development host has no operator or project review.
            #if DEBUG && !AIDES_OAUTH_TESTING && !AIDES_RELEASE_BUILD
            #expect(throws: ComponentAdapterError.unavailable) {
                try ServiceCredentials.apply("fixture-only", account: account, endpoint: endpoint,
                                             url: &url, headers: &headers)
            }
            #expect(headers.isEmpty)
            #endif
            let approval = try Self.approval()
            try approval.apply("fixture-only", method: "GET", url: url, headers: &headers)
            let wire = try ServiceTransport.fields(endpoint, url: url, method: "GET", headers: headers, size: nil)
            #expect(wire.first(name: "x-goog-api-key") == "fixture-only")
            #expect(wire.first(name: "authorization") == nil)
            let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            #expect(query == parameters)
            let foreign = try ServiceEndpoint(official: "https://other.example/youtube/v3")
            let badPath = try endpoint.url(segments: ["search", "other"], query: parameters)
            let other = try foreign.url(segments: path, query: parameters)
            for (verb, target) in [("POST",url), ("GET",badPath), ("GET",other)] {
                var result = [String:String]()
                #expect(throws: ComponentAdapterError.denied) {
                    try approval.apply("fixture-only", method: verb, url: target, headers: &result)
                }
                #expect(result.isEmpty)
                #expect(throws: ServiceTransportError.request) {
                    try ServiceTransport.fields(endpoint, url: target, method: verb, headers: headers, size: nil)
                }
            }
            for field in ["key", "$key", "quotaUser", "access_token"] {
                let injected = try endpoint.url(segments: path, query: parameters + [.init(name: field, value: "other")])
                var result = [String:String]()
                #expect(throws: ComponentAdapterError.denied) {
                    try approval.apply("fixture-only", method: "GET", url: injected, headers: &result)
                }
                #expect(result.isEmpty)
            }
            return Self.response(#"{"items":[]}"#)
        }
        let empty = try await client.page(Self.input)
        #expect(empty["summary"]?.arrayValue?.first?["status"] == .string("empty"))
        #expect(empty["nextPageToken"] == nil)
    }

    @Test func repeatedAcrossPagesAndOriginalTextArePreserved() async throws {
        let client = YouTubePublicSearch { _, query in
            if let page = query.first(where: { $0.name == "pageToken" }) {
                #expect(page.value == "CAoQAA")
                return Self.response("{\"items\":[\(Self.item)]}")
            }
            return Self.response("{\"items\":[\(Self.item)],\"nextPageToken\":\"CAoQAA\"}")
        }
        let first = try await client.page(Self.input)
        let next = try #require(first["nextPageToken"])
        let second = try await client.page(.object(["query": .string("C++ & 练习"), "pageToken": next]))
        #expect(second["nextPageToken"] == nil)
        #expect(first["items"] == second["items"])
        let video = try #require(first["items"]?.arrayValue?.first)
        #expect(video["url"] == .string("https://www.youtube.com/watch?v=Example0001"))
        #expect(video["title"] == .string("Notes &amp; practice"))
        #expect(video["channelTitle"] == .string("Sample"))
        #expect(video.objectValue?.count == 6)
        #expect(video["description"] == nil && video["thumbnails"] == nil)
    }

    @Test func malformedResultsAreNotEmptyAndNoLinksAreFollowed() async throws {
        let many = Array(repeating: Self.item, count: 11).joined(separator: ",")
        for content in ["{}", #"{"items":[],"error":{}}"#, #"{"items":[],"nextPageToken":"https://fixture.invalid"}"#,
                        "{\"items\":[\(many)]}", #"{"items":[null]}"#,
                        "{\"items\":[\(Self.item.replacingOccurrences(of: "Example0001", with: "bad&arg=1"))]}",
                        "{\"items\":[\(Self.item.replacingOccurrences(of: "youtube#video", with: "youtube#channel"))]}"] {
            let client = YouTubePublicSearch { _, _ in Self.response(content) }
            await #expect(throws: ComponentAdapterError.invalid) { try await client.page(Self.input) }
        }
        let loop = YouTubePublicSearch { _, _ in Self.response(#"{"items":[],"nextPageToken":"CAoQAA"}"#) }
        await #expect(throws: ServiceTransportError.pagination) {
            try await loop.page(.object(["query": .string("music"), "pageToken": .string("CAoQAA")]))
        }
    }

    @Test func malformedInputsStopBeforeNetwork() async {
        let client = YouTubePublicSearch { _, _ in
            Issue.record("Unexpected outbound search")
            throw ComponentAdapterError.failed
        }
        let invalid: [CJ] = [.object([:]), .object(["query": .string(" ")]),
            .object(["query": .string(String(repeating: "a", count: 161))]),
            .object(["query": .string("music"), "pageToken": .null]),
            .object(["query": .string("music"), "pageToken": .string("x&key=fixture")]),
            .object(["query": .string("music"), "channelId": .string("UC1234567890123456789012")])]
        for input in invalid {
            await #expect(throws: ComponentAdapterError.invalid) { try await client.page(input) }
        }
    }

    @Test func serviceFailuresNeverLookLikeSuccessfulEmptyPages() async throws {
        for (code, reason, status) in [(401,"authError","restricted"),(403,"forbidden","restricted"),
            (403,"quotaExceeded","rateLimited"),(429,"","rateLimited"),(503,"","unavailable"),
            (400,"invalidPageToken","invalidPage"), (504,"","timeout")] {
            let result = try await YouTubePublicSearch { _, _ in
                Self.response("{\"error\":{\"errors\":[{\"reason\":\"\(reason)\"}]}}", status: code)
            }.page(Self.input)
            let summary = try #require(result["summary"]?.arrayValue?.first)
            #expect(summary["status"] == .string(status))
            #expect(result["items"] == .array([]) && result["nextPageToken"] == nil)
            if status == "rateLimited" { #expect(summary["retryAfter"] == .int(12)) }
        }
        for (error, status) in [(ServiceTransportError.timeout,"timeout"),(.connection,"offline")] {
            let result = try await YouTubePublicSearch { _, _ in throw error }.page(Self.input)
            #expect(result["summary"]?.arrayValue?.first?["status"] == .string(status))
        }
        let cancelled = YouTubePublicSearch { _, _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) { try await cancelled.page(Self.input) }
    }
}
