import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN13bRequestTests {
    private func search(_ page: String = "1") throws -> TMDBRequest {
        try TMDBRequest(operation: "searchtitles", input: .object([
            "language": .string("en-US"), "query": .string("A+B & Dawn"), "page": .string(page)
        ]))
    }

    private func details(_ id: String = "88", kind: String = "tv") throws -> TMDBRequest {
        try TMDBRequest(operation: "titledetails", input: .object([
            "language": .string("zh-CN"), "kind": .string(kind), "tmdbId": .string(id)
        ]))
    }

    private func read(_ request: TMDBRequest, _ json: String, status: Int = 200) async throws -> CJ {
        try await request.fetch { _, _ in
            ServiceResponse(status: status, headers: [:], body: Data(json.utf8))
        }
    }

    @Test func rejectInjectedAndUnscopedRequests() throws {
        for bad in ["", "0", "-1", "+1", "01", "501", "1/2", "1?api_key=secret"] {
            #expect(throws: ComponentAdapterError.invalid) { try search(bad) }
        }
        for bad in ["0", "1e2", "88.0", "01", "-3", "2147483648", "88/images", "../88"] {
            #expect(throws: ComponentAdapterError.invalid) { try details(bad) }
        }
        #expect(throws: ComponentAdapterError.invalid) { try details(kind: "person") }
        #expect(throws: ComponentAdapterError.invalid) {
            try TMDBRequest(operation: "searchtitles", input: .object([
                "query": .string("Title"), "page": .string("1"), "language": .string("en-US"),
                "history": .string("Trakt")
            ]))
        }
    }

    @Test func separateNamespacesAndNoPersonOrPictureProjection() async throws {
        let body = #"""
        {"page":2,"total_pages":3,"results":[
          {"media_type":"person","name":"Cast","id":88},
          {"media_type":"movie","title":"Dawn","adult":false,"id":88,"release_date":"2024-02-29","poster_path":"hidden"},
          {"media_type":"tv","name":"Dawn","adult":false,"id":88,"first_air_date":"2023-02-29"},
          {"media_type":"movie","title":"Filtered","id":9,"adult":true}]}
        """#
        let reply = try await search("2").fetch { path, items in
            #expect(path == ["search", "multi"])
            let url = try ServiceEndpoint(official: "https://api.themoviedb.org/3").url(segments: path, query: items)
            #expect(url.absoluteString == "https://api.themoviedb.org/3/search/multi?query=A%2BB%20%26%20Dawn&page=2&include_adult=false&language=en-US")
            return ServiceResponse(status: 200, headers: [:], body: Data(body.utf8))
        }
        #expect(reply["summary"]?.arrayValue?.first?["nextPage"] == .string("3"))
        #expect(reply["titles"] == .array([
            .object(["kind": .string("movie"), "title": .string("Dawn"), "tmdbId": .string("88"), "date": .string("2024-02-29")]),
            .object(["kind": .string("tv"), "title": .string("Dawn"), "tmdbId": .string("88")])
        ]))
    }

    @Test func explicitDetailsAndMissingRuntime() async throws {
        let tv = try await details().fetch { path, items in
            #expect(path == ["tv", "88"])
            #expect(items == [URLQueryItem(name: "language", value: "zh-CN")])
            let body = #"{"id":88,"adult":false,"name":"夜潮","number_of_seasons":2,"overview":"山谷里的灯光。","backdrop_path":"private"}"#
            return ServiceResponse(status: 200, headers: [:], body: Data(body.utf8))
        }
        #expect(tv["titles"] == .array([.object([
            "kind": .string("tv"), "title": .string("夜潮"), "tmdbId": .string("88"),
            "seasons": .int(2), "overview": .string("山谷里的灯光。")
        ])]))
        let movie = try await read(details(kind: "movie"), #"{"id":88,"adult":false,"original_title":"Dawn","runtime":0}"#)
        #expect(movie["titles"]?.arrayValue?.first?["minutes"] == nil)
        #expect(movie["titles"]?.arrayValue?.first?["title"] == .string("Dawn"))
        await #expect(throws: ComponentAdapterError.denied) {
            try await read(details(), #"{"id":88,"adult":true,"name":"Restricted"}"#)
        }
    }

    @Test func rejectMismatchedIdentityPagingOrBrokenResponse() async throws {
        for body in [#"{"id":89,"adult":false,"name":"Other"}"#, #"{"id":88,"id":89,"adult":false,"name":"Other"}"#,
                     #"{"id":88,"media_type":"movie","name":"Other"}"#, #"{"id":88,"adult":false,"title":"Film"}"#] {
            await #expect(throws: ComponentAdapterError.invalid) { try await read(details(), body) }
        }
        let row = #"{"id":88,"media_type":"tv","adult":false,"name":"Dawn"}"#
        for body in ["{}", #"{"page":2,"total_pages":2,"results":[]}"#,
                     #"{"page":1,"total_pages":1,"results":[\#(row),\#(row)]}"#] {
            await #expect(throws: ComponentAdapterError.invalid) { try await read(search(), body) }
        }
        let empty = try await read(search(), #"{"page":1,"total_pages":0,"results":[]}"#)
        #expect(empty["summary"]?.arrayValue?.first?["status"] == .string("empty"))
    }

    @Test func failureIsNotAnEmptyListOrFallback() async throws {
        for status in [401, 403] {
            await #expect(throws: ComponentAdapterError.denied) { try await read(details(), "{}", status: status) }
        }
        for (code, state) in [(404, "notFound"), (429, "rateLimited"), (503, "unavailable")] {
            let result = try await read(details(), "{}", status: code)
            #expect(result["summary"]?.arrayValue?.first?["status"] == .string(state))
            #expect(result["titles"] == .array([]))
        }
        for failure in [ServiceTransportError.connection, .timeout] {
            let result = try await search().fetch { _, _ in throw failure }
            #expect(result["summary"]?.arrayValue?.first?["status"] == .string("offline"))
        }
        await #expect(throws: CancellationError.self) { try await search().fetch { _, _ in throw CancellationError() } }
    }
}
