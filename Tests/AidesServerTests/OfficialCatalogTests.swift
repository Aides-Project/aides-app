import AidesCore
import CryptoKit
import Foundation
import Testing
@testable import AidesServer

struct OfficialCatalogTests {
    private struct Vectors: Decodable {
        struct Example: Decodable {
            let name: String
            let document: String
            let previous: OfficialCatalog.Stamp?
            let valid: Bool
        }
        let now: String
        let keys: [String: String]
        let cases: [Example]
    }

    @Test func sharedNodeAndSwiftContract() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Fixtures/Registry/vectors.json")
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
        let now = try #require(ISO8601DateFormatter().date(from: vectors.now))
        #expect(vectors.cases.count >= 25)
        for example in vectors.cases {
            let bytes = Data(example.document.utf8)
            let accepted: Bool
            do {
                let catalog = try OfficialCatalog(bytes, keys: vectors.keys)
                try catalog.stamp.validate(after: example.previous)
                try catalog.checkTime(now)
                accepted = true
            } catch { accepted = false }
            #expect(accepted == example.valid, "Registry example \(example.name)")
            #expect(throws: (any Error).self) { try OfficialCatalog(bytes, keys: OfficialCatalog.trustedKeys) }
        }
    }
    @Test func redirectsAreLimitedToCommunityAssets() throws {
        let index = try #require(URL(string: OfficialCatalog.url))
        let package = try #require(URL(string:"https://registry.aides.dev/packages/test/1.0.0/test-1.0.0.zip"))
        let community = try #require(URL(string:"https://github.com/user/project/releases/download/v1.0.0/test.zip"))
        let cdn = try #require(URL(string:"https://release-assets.githubusercontent.com/a-file"))
        for source in [index,package] {
            for target in [index,package,community,cdn] {
                #expect(!ComponentDistribution.allowsRedirect(from:source, to:target))
            }
        }
        #expect(!ComponentDistribution.allowsRedirect(from:community, to:cdn))
        for invalid in ["https://github.com.example.test/", "http://github.com/", "https://user@github.com/",
                        "https://github.com:9443/", "https://registry.aides.dev/"] {
            let target = try #require(URL(string:invalid))
            #expect(!ComponentDistribution.allowsRedirect(from:community, to:target))
        }
    }
}
