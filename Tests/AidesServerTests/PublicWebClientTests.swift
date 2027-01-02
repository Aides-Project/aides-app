#if DEBUG
import Foundation
import Testing
@testable import AidesServer

struct PublicWebClientTests {
    private actor Wire {
        var writes = [String]()
        var allowed = true
        func revoke() { allowed = false }
        func check() throws {
            guard allowed else { throw ServiceTransportError.address }
        }
        func record(_ url: URL) { writes.append(url.absoluteString) }
    }

    private static func fixture(_ wire: Wire, _ handler: @escaping @Sendable (URL) async throws -> ServiceResponse) -> PublicWebClient {
        PublicWebClient(testFetch: { url, _, _, write in
            try await write()
            await wire.record(url)
            return try await handler(url)
        }, authorize: { try await wire.check() })
    }

    private static func reply(_ status: Int = 200, type: String = "text/plain",
                              to: String? = nil, text: String = "") -> ServiceResponse {
        var fields = ["content-type": type]
        fields["location"] = to
        return ServiceResponse(status: status, headers: fields, body: Data(text.utf8))
    }

    @Test func approvedQueryOnlyAndNoImplicitOpening() async throws {
        let wire = Wire()
        let query = "中文 +&?#"
        let target = "https://api.mwmbl.org/api/v2/search/?q=%E4%B8%AD%E6%96%87%20%2B%26%3F%23"
        let urls = ["http://example.com/", "https://127.0.0.1/", "https://example.com/?access_token=sample",
                    "https://example.com/0#heading"] + (0...9).map { "https://example.com/\($0)" }
        let rows = urls.map { ["url": $0, "title": "<b>Result</b>", "content": "Text &amp; " + String(repeating: "书", count: 300)] }
        let data = try JSONSerialization.data(withJSONObject: ["query": query, "number_of_results": rows.count, "results": rows])
        let client = Self.fixture(wire) { _ in
            ServiceResponse(status: 200, headers: ["content-type": "application/json; charset=utf-8"], body: data)
        }
        let hits = try await client.search(query: query)
        #expect(await wire.writes == [target])
        #expect(hits.map(\.url) == (0...9).map { "https://example.com/\($0)" })
        #expect(hits.allSatisfy { $0.title == "Result" && $0.snippet.hasPrefix("Text & ") && $0.snippet.utf8.count <= 768 })
    }

    @Test func shortSearchRecordsAreBoundedByResponseBytesNotARowQuota() throws {
        let rows = (1...513).map { ["url": "https://example.com/\($0)"] }
        let data = try JSONSerialization.data(withJSONObject: ["query": "public", "number_of_results": rows.count, "results": rows])
        let hits = try MwmblSearch.hits(data, query: "public")
        #expect(hits.map(\.url) == rows.compactMap { $0["url"] })
        #expect(throws: WebAccessError.tooLarge) {
            try MwmblSearch.hits(Data(repeating: 32, count: MwmblSearch.responseBytes + 1), query: "public")
        }
    }

    @Test func genuineNoMatchIsDifferentFromRefusalAndFailure() async throws {
        let empty = #"{"query":"empty","number_of_results":0,"results":[]}"#
        let json = "application/json"
        let client = Self.fixture(Wire()) { _ in Self.reply(type: json, text: empty) }
        #expect(try await client.search(query: "empty").isEmpty)
        let cases: [(ServiceResponse, WebAccessError)] = [
            (Self.reply(type: json, text: "{}"), .unavailable),
            (Self.reply(type: json, text: empty.replacingOccurrences(of: "empty", with: "other")), .unavailable),
            (Self.reply(type: json, text: empty.replacingOccurrences(of: ":0", with: ":1")), .unavailable),
            (Self.reply(type: json, text: #"{"query":"empty","number_of_results":1,"results":[{"url":"http://example.com/"}]}"#), .blocked),
            (Self.reply(type: json, text: String(repeating: "x", count: (512 << 10) + 1)), .tooLarge),
            (Self.reply(type: "text/html", text: empty), .unsupported),
            (Self.reply(302, to: "https://example.com/"), .blocked),
            (Self.reply(403), .blocked), (Self.reply(429), .blocked), (Self.reply(503), .unavailable)
        ]
        for (value, reason) in cases {
            let wire = Wire()
            let failed = Self.fixture(wire) { _ in value }
            await #expect(throws: reason) { try await failed.search(query: "empty") }
            #expect(await wire.writes.count == 1)
        }
        let pacer = MwmblPacer()
        try await pacer.wait(until: .now + .seconds(1))
        await #expect(throws: WebAccessError.blocked) { try await pacer.wait(until: .now + .milliseconds(10)) }
    }

    @Test func invalidInputNeverReachesTransport() async {
        let wire = Wire()
        let client = Self.fixture(wire) { _ in Self.reply(text: "unexpected") }
        for input in ["", "  ", "first\r\nsecond", String(repeating: "a", count: 1025)] {
            await #expect(throws: WebAccessError.self) { try await client.search(query: input) }
        }
        for input in ["http://example.com/", "https://example.com:444", "file:///tmp/file",
                      "https://127.1/", "https://2130706433/", "https://[::ffff:10.0.0.1]/",
                      "https://host.local/", "https://host.internal/", "https://host.arpa/",
                      "https://user:pass@example.com", "https://@example.com", "https://example.com/%0d",
                      "https://example.com\\foo/", "https://example.com/%xx", "https://example.com//foo",
                      "https://example.com/?%61ccess_token=sample", "https://example.com/?X-Amz-Signature=sample",
                      "https://api.mwmbl.org/api/v2/search/?q=unapproved", "https://%65xample.com"] {
            await #expect(throws: WebAccessError.self) { try await client.open(url: input, offset: 0) }
        }
        for offset in [-1, 1, 6144, Int.max] {
            await #expect(throws: WebAccessError.invalidOffset) {
                try await client.open(url: "https://example.com/", offset: offset)
            }
        }
        #expect(await wire.writes.isEmpty)
    }

    @Test func aliasesShareOneStableSnapshotAtIssuedUnicodeBoundaries() async throws {
        let wire = Wire()
        let original = "https://example.com/dir/start"
        let final = "https://www.example.com/中文".addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)!
        let firstText = String(repeating: "a", count: 6143)
        let rest = "👩🏽‍🔬 + e\u{301} 数据"
        let client = Self.fixture(wire) { url in
            switch url.path {
            case "/dir/start": return Self.reply(301, to: "../canonical")
            case "/canonical": return Self.reply(308, to: "//www.example.com/中文")
            default: return Self.reply(type: "text/html", text: "<title>测试</title><p>\(firstText)\(rest)</p>")
            }
        }
        let first = try await client.open(url: original + "#top", offset: 0)
        #expect(first.title == "测试" && first.url == final && first.text == firstText)
        let offset = try #require(first.nextOffset)
        #expect(offset == firstText.utf8.count)
        for name in [original, final, original + "#fragment"] {
            let part = try await client.open(url: name, offset: offset)
            #expect(part.nextOffset == nil && part.text == rest && part.url == final)
            await #expect(throws: WebAccessError.invalidOffset) { try await client.open(url: name, offset: offset + 1) }
        }
        await wire.revoke()
        await #expect(throws: WebAccessError.denied) { try await client.open(url: final, offset: offset) }
        #expect(await wire.writes == [original, "https://example.com/canonical", final])
    }

    @Test func invalidRedirectsStopAtTheFirstHop() async {
        let origin = "https://example.com/start"
        for location in ["http://example.com/", "https://127.0.0.1/", "//host.local/", "//user:password@example.com",
                         "https://example.com:8443", "https://other.org/", "https://example.com.attacker.org/",
                         "https://www.example.com/a?q=x", "https://example.com/?key=x", "#same", "///example.com"] {
            let wire = Wire()
            let client = Self.fixture(wire) { _ in Self.reply(302, to: location) }
            await #expect(throws: WebAccessError.blocked) { try await client.open(url: origin, offset: 0) }
            #expect(await wire.writes == [origin])
        }
        let wire = Wire()
        let client = Self.fixture(wire) { url in Self.reply(307, to: url.path + "x") }
        await #expect(throws: WebAccessError.blocked) { try await client.open(url: origin, offset: 0) }
        #expect(await wire.writes.count == 4)
    }

    @Test func onlyTheSuccessfulResponseSuppliesTextWithoutFollowingPageControls() async throws {
        let origin = "https://example.com/guide"
        let html = """
            <title>安全验证</title><p>Checking your browser</p>
            <form action="/verify"><button>Check</button></form>
            <script src="/load"></script><iframe src="/frame"></iframe>
            """
        for status in [200, 401, 403, 407, 429, 451] {
            let wire = Wire()
            let client = Self.fixture(wire) { _ in Self.reply(status, type: "text/html", text: html) }
            if status == 200 {
                let page = try await client.open(url: origin, offset: 0)
                #expect(page.url == origin && page.title == "安全验证" && page.text == "Checking your browser")
            } else {
                await #expect(throws: WebAccessError.blocked) { try await client.open(url: origin, offset: 0) }
            }
            #expect(await wire.writes == [origin])
        }
    }

    @Test func failedOrTruncatedResponsesAreNeverEvidence() async {
        let cases: [(ServiceResponse, WebAccessError)] = [
            (Self.reply(206, text: "incomplete"), .unavailable),
            (ServiceResponse(status: 200, headers: ["content-range": "bytes 0-1/8", "content-type": "text/plain"], body: Data("ok".utf8)), .unavailable),
            (Self.reply(404), .unavailable),
            (Self.reply(429), .blocked),
            (Self.reply(type: "application/pdf", text: "not text"), .unsupported),
            (Self.reply(text: String(repeating: "x", count: (2 << 20) + 1)), .tooLarge)
        ]
        for (value, reason) in cases {
            let client = Self.fixture(Wire()) { _ in value }
            await #expect(throws: reason) { try await client.open(url: "https://example.com/", offset: 0) }
        }
        let errors: [(any Error, WebAccessError)] = [
            (ServiceTransportError.timeout, .timedOut), (ServiceTransportError.connection, .unavailable),
            (ServiceTransportError.address, .denied), (ServiceTransportError.limit, .tooLarge),
            (URLError(.cannotConnectToHost), .unavailable)
        ]
        for (problem, reason) in errors {
            let client = Self.fixture(Wire()) { _ in throw problem }
            await #expect(throws: reason) { try await client.search(query: "sample") }
        }
    }

    @Test func revokeBeforeWriteOrAfterAResponseAndCancel() async {
        let origin = "https://example.com/"
        for code in [200, 301] {
            let wire = Wire()
            let client = Self.fixture(wire) { _ in
                await wire.revoke()
                return Self.reply(code, to: "/other", text: "revoked")
            }
            await #expect(throws: WebAccessError.denied) { try await client.open(url: origin, offset: 0) }
            #expect(await wire.writes == [origin])
        }
        let wire = Wire()
        let client = PublicWebClient(testFetch: { url, _, _, write in
            await wire.revoke()
            try await write()
            await wire.record(url)
            return Self.reply(text: "unexpected")
        }, authorize: { try await wire.check() })
        await #expect(throws: WebAccessError.denied) { try await client.open(url: origin, offset: 0) }
        #expect(await wire.writes.isEmpty)
        let cancelled = Self.fixture(Wire()) { _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) { try await cancelled.open(url: origin, offset: 0) }
    }
    @Test func exhaustedOrExpiredSearchSlotsDoNotWrite() async throws {
        let pacer = MwmblPacer()
        await #expect(throws: WebAccessError.denied) {
            try await pacer.wait(until: .now + .seconds(1)) { throw WebAccessError.denied }
        }
        // A rejected request did not consume even a throttle slot.
        try await pacer.wait(until: .now + .milliseconds(250))
        await #expect(throws: WebAccessError.timedOut) { try await pacer.wait(until: .now) }
    }

    @Test func pressureExpiresOnlyOldSnapshotsAndNeverRefetchesForACursor() async throws {
        let wire = Wire()
        let client = PublicWebClient(testFetch: { url, _, _, write in
            try await write()
            await wire.record(url)
            return Self.reply(text: String(repeating: "a", count: 6144) + url.path)
        }, authorize: { try await wire.check() }, cacheLimit: 13_000)
        let base = "https://example.com/"
        for n in 1...2 {
            let page = try await client.open(url: base + String(n), offset: 0)
            #expect(!page.cached && page.nextOffset == 6144)
        }
        #expect(try await client.open(url: base + "1", offset: 6144).text == "/1")
        _ = try await client.open(url: base + "3", offset: 0)
        await #expect(throws: WebAccessError.invalidOffset) {
            try await client.open(url: base + "2", offset: 6144)
        }
        #expect(try await client.open(url: base + "1", offset: 6144).text == "/1")
        #expect(await wire.writes.count == 3)
        let refreshed = try await client.open(url: base + "1", offset: 0)
        #expect(!refreshed.cached)
        #expect(await wire.writes.count == 4)
        await wire.revoke()
        await #expect(throws: WebAccessError.denied) {
            try await client.open(url: base + "1", offset: 6144)
        }
        #expect(await wire.writes.count == 4)
    }

    @Test func moreThanEightPagesKeepTheirOwnCursorsOnlyInThisTask() async throws {
        let wire = Wire()
        let base = "https://example.com/"
        let client = Self.fixture(wire) { _ in Self.reply(text: String(repeating: "a", count: 6144) + "end") }
        for i in 0..<12 {
            let first = try await client.open(url: base + String(i), offset: 0)
            #expect(first.nextOffset == 6144)
        }
        let page = try await client.open(url: base + "0", offset: 6144)
        #expect(page.text == "end" && page.nextOffset == nil && page.cached)
        let other = Self.fixture(wire) { _ in Self.reply(text: "updated") }
        await #expect(throws: WebAccessError.invalidOffset) { try await other.open(url: base + "0", offset: 6144) }
        #expect(await wire.writes.count == 12)
        #expect(try await other.open(url: base + "0", offset: 0).text == "updated")
    }
}
#endif
