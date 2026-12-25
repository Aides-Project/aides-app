#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GitHubSelectionTests {
    static let registration = TrustedOAuth.Registration(
        review:.init(environment:.testing,service:.github,reference:"isolated",
                     checks:[.publicClient,.identity,.refresh,.revocation,.deviceFlow,.installationSelection],
                     scopes:["offline_access"]),
        clientID:"Iv1.0123456789abcdef",
        github:.init(appID:518,slug:"fixture",owner:"org",name:"Test",
                     permissions:["metadata":"read","pull_requests":"write","checks":"read"]))

    static let repo = GitHubAppRepository(userID:17,appID:518,installationID:81,ownerID:24,repositoryID:45,
                                          owner:"org",repo:"demo",scopes:GitHubAppOAuth.scopes)

    @Test func oneSelectedRepositoryBoundToOneOAuthGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixture = try await AccountFixture(root)
        let installation = try await GitHubAppTrustTests.install(fixture)
        let fields: [String:CJ] = ["installation":.id(installation),"entry":.string("repository"),"name":.string("Account"),
            "origin":.string("https://api.github.com"),"declaration":.string("account"),"subject":.string("17"),
            "method":.string("oauth"),"scopes":.array([.string("pulls.read")])]
        var state = await fixture.service.store.snapshot()
        let account = try HostAccount(registration:.object(fields),id:UUID(),generation:UUID(),
                                      owner:fixture.owner.id,state:state,oauth:true)
        let row = try CJ.encoding(account)
        state.components.connections[account.id] = row
        let registry = ComponentRegistry(workspace:fixture.service.host.directory)
        let raw: [String:CJ] = ["installation":.id(installation),"entry":.string("repository"),
            "area":.id(fixture.area.id),"kind":.string("connector"),"connection":.id(account.id),
            "resources":.array([.string("org/demo")]),"githubRepository":try CJ.encoding(Self.repo),
            "operations":.array([.string("list")])]
        try GitHubAppOAuth.$reviewed.withValue(Self.registration) {
            let repo = try GitHubAppRepository.selection(.object(raw),for:account)
            #expect(repo.permits(["comments","inspect"],for:account))
            #expect(!repo.permits(["checks","inspect"],for:account))
            #expect(!repo.permits(["post"],for:account))
            #expect(throws:(any Error).self) {
                try state.saveBinding(.object(raw),registry:registry,device:fixture.remote.id)
            }
            for (name,value) in [("resources",CJ.array([.string("org/another")])),("githubRepository",.null),
                                 ("connection",.id(UUID()))] {
                var changed = raw
                changed[name] = value
                #expect(throws:(any Error).self) { try GitHubAppRepository.selection(.object(changed),for:account) }
            }
            #expect(throws:(any Error).self) {
                try fixture.vault.httpKey(for:account.id,in:state)
            }
            #expect(throws:(any Error).self) {
                try state.checkConnection(row,id:account.id,operation:.object(["connection":.string("account"),
                    "execution":.object(["adapter":.string("http"),"url":.string("https://api.github.com/user")])]),
                    definition:.object([:]))
            }
        }
    }
}
#endif
