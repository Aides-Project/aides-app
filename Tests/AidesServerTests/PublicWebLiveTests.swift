#if DEBUG
import Foundation
import Testing
@testable import AidesServer

/// Optional integration probes. Only these fixed public examples can be
/// submitted. No dynamic query, account settings or chat data are read.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_PUBLIC_WEB_SMOKE"] == "public-examples"))
struct PublicWebLiveTests {
    @Test func english() async throws {
        let hits = try await PublicWebClient().search(query: "open source search engine")
        let hosts = Set(hits.compactMap { URL(string: $0.url)?.host() })
        print("Mwmbl en hits \(hits.count), hosts \(hosts.sorted())")
        #expect(hosts.count >= 2)
    }

    @Test func chinese() async throws {
        let hits = try await PublicWebClient().search(query: "维基百科")
        let hosts = Set(hits.compactMap { URL(string: $0.url)?.host() })
        print("Mwmbl zh hits \(hits.count), hosts \(hosts.sorted())")
        #expect(Set(hits.map(\.url)).count == hits.count)
    }

    @Test func unmatched() async throws {
        let hits = try await PublicWebClient().search(query: "qxyzwvuopnmzaqxwyts")
        print("Mwmbl synthetic query hits \(hits.count)")
        #expect(hits.isEmpty)
    }

    @Test func example() async throws {
        let page = try await PublicWebClient().open(url: "https://developer.mwmbl.org/", offset: 0)
        print("Example page \(page.text.utf8.count) bytes")
        #expect(page.title.lowercased().contains("mwmbl"))
        #expect(page.text.lowercased().contains("anonymous"))
        #expect(page.text.utf8.count <= 6144)
    }

    @Test func continuation() async throws {
        let client = PublicWebClient()
        let first = try await client.open(url: "https://www.rfc-editor.org/rfc/rfc9110.txt", offset: 0)
        let offset = try #require(first.nextOffset)
        let second = try await client.open(url: first.url, offset: offset)
        print("RFC 9110 first \(first.text.utf8.count) bytes, second \(second.text.utf8.count) bytes")
        #expect(first.text.contains("HTTP Semantics"))
        #expect(first.url == second.url && first.text != second.text)
        #expect(offset == first.text.utf8.count && offset <= 6144)
        #expect(second.nextOffset == offset + second.text.utf8.count)
    }
}
#endif
