#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GitHubAppTrustTests {
    static func install(_ fixture: AccountFixture, trusted: Bool = true) async throws -> UUID {
        let manifest = #"""
        {"id":"github","name":"GitHub","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"repository","name":"Repository","entry":"connector/repository.json"}]}
        """#
        let connector = #"""
        {"connections":[{"id":"account","origin":"https://api.github.com"}],
         "operations":[{"id":"list","connection":"account","name":"List","input":{"type":"object"},"output":{"type":"object"},
            "availability":["view"],"effects":["read","outbound"],
            "execution":{"adapter":"http","method":"GET","url":"https://api.github.com/repos/list"}}]}
        """#
        let files = ["component.json":Data(manifest.utf8),"connector/repository.json":Data(connector.utf8)]
        return try await fixture.service.store.update { state in
            let registry = ComponentRegistry(workspace:fixture.service.host.directory)
            let digest = try TaskBasis.fingerprint(files.mapValues(LocalImport.digest))
            try registry.install(LocalImport(source:digest,files:files),state:&state)
            let id = try #require(state.installed?.values.first { $0.manifest.id == "github" }?.installation)
            if trusted {
                state.installed?[id.uuidString]?.github = ComponentOrigin(repository:"Aides-Project/comp-github",
                    ownerID:OfficialCatalog.ownerID,repositoryID:1499018149,version:"1.0.0",digest:digest)
            }
            return id
        }
    }

    @Test func pinnedProvenanceAndExplicitMethod() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let id = try await Self.install(f)
        let state = await f.service.store.snapshot()
        var package = try #require(state.installed?[id.uuidString])
        #expect(GitHubAppOAuth.trusted(package,installation:id))
        #expect(!GitHubAppOAuth.trusted(package,installation:UUID()))
        package.github = nil
        #expect(!GitHubAppOAuth.trusted(package,installation:id))
        let fields: [String:CJ] = ["installation":.id(id),"entry":.string("repository"),"name":.string("Account"),
            "origin":.string("https://api.github.com"),"declaration":.string("account"),"subject":.string("oauth"),
            "method":.string("oauth"),"scopes":.array([.string("pulls.read")])]
        func account(_ extra: [String:CJ] = [:], oauth: Bool = true) throws -> HostAccount {
            try HostAccount(registration:.object(fields.merging(extra) { _,v in v }), id:UUID(),generation:UUID(),
                            owner:f.owner.id,state:state,oauth:oauth)
        }
        #expect(try account().installation == id)
        #expect(throws:(any Error).self) { try account(["method":.string("token")],oauth:false) }
        #expect(throws:(any Error).self) { try account(["subject":.string("001")]) }
        #expect(throws:(any Error).self) { try account(["scopes":.array([.string("repo")])]) }
        #expect(throws:(any Error).self) { try account(["endpoint":.string("https://example.org")]) }
    }
}
#endif
