#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Trust the isolated keyring supplied by the local test operator. Never
/// resolve a key through the component distribution or a network request.
struct SignedOAuthMirror {
    private let folder: URL
    let keys: [String:String]

    init() throws {
        folder = URL(filePath:try #require(ProcessInfo.processInfo.environment["AIDES_SIGNED_OAUTH_MIRROR"]))
        keys = try JSONDecoder().decode([String:String].self, from:Data(contentsOf:folder.appending(path:"keys.json")))
    }

    func source(_ revision: Int) -> ComponentDistribution {
        ComponentDistribution(keys:keys) { url in
            let file: String
            switch url {
            case OfficialCatalog.url: file = "v2/index.json"
            case "https://registry.aides.dev/packages/demo/1.0.0/demo-1.0.0.zip":
                file = "packages/demo/1.0.0/demo-1.0.0.zip"
            case "https://registry.aides.dev/oauth/v1/index.json":
                guard revision > 0 else { throw URLError(.notConnectedToInternet) }
                file = "oauth/v1/snapshots/\(revision).json"
            default: throw URLError(.badURL)
            }
            return try Data(contentsOf:folder.appending(path:file))
        }
    }
}

struct SignedOAuthMirrorTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SIGNED_OAUTH_MIRROR"] != nil))
    func isolatedTrustAndArchive() async throws {
        let mirror = try SignedOAuthMirror()
        let distribution = mirror.source(1)
        let bytes = try await distribution.fetch(OfficialCatalog.url)
        #expect(throws:(any Error).self) { try OfficialCatalog(bytes,keys:OfficialCatalog.trustedKeys) }
        await #expect(throws:(any Error).self) { try await distribution.fetch("https://registry.aides.dev/keys.json") }
        let index = try OfficialCatalog(bytes,keys:mirror.keys)
        try index.checkTime()
        let entry = try #require(index.entries.first)
        #expect(index.entries.count == 1 && entry["id"] == .string("demo") && entry["version"] == .string("1.0.0"))
        let (_, origin) = try await distribution.download(entry,advertised:HostCapability.advertisement)
        #expect(origin.official && origin.digest == entry["digest"]?.text)
    }
}
#endif
