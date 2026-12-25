#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GitHubRepositoryChoicesTests {
    @Test func pairedManagementUsesTheVaultAndOnlyProjectsAuthorizedChoices() async throws {
        try await GitHubAppAPITests().isolated { peer in
            let review = TrustedOAuth.Registration(
                review: .init(environment: .testing, service: .github, reference: "github.testing.1",
                    checks: [.publicClient, .identity, .refresh, .revocation, .distribution, .deviceFlow, .installationSelection],
                    scopes: ["offline_access"]),
                clientID: "Iv23" + String(repeating: "A", count: 16),
                github: .init(appID: 518, slug: "example", owner: "org", name: "Example",
                    permissions: ["metadata": "read", "pull_requests": "write", "checks": "read"]))
            try await GitHubAppOAuth.$reviewed.withValue(review) {
                let provider = try GitHubAppOAuth.profile()
                let coordinator = OAuthCoordinator(providers: [provider], transport: peer.transport)
                try await OAuthCoordinator.$current.withValue(coordinator) {
                    let fixture = try await AccountFixture(peer.root.appending(path: "workspace"))
                    let installation = try await GitHubAppTrustTests.install(fixture)
                    let store = fixture.service.store
                    let state = await store.snapshot()
                    let id = UUID(), generation = UUID()
                    func principal(_ subject: String) throws -> HostAccount {
                        try HostAccount(registration: .object([
                            "installation": .id(installation), "entry": .string("repository"), "name": .string("Host"),
                            "origin": .string("https://api.github.com"), "declaration": .string("account"),
                            "subject": .string(subject), "method": .string("oauth"), "scopes": .array([.string("pulls.read")])
                        ]), id: id, generation: generation, owner: fixture.owner.id, state: state, oauth: true)
                    }
                    let now = Int(Date.now.timeIntervalSince1970)
                    let pending = try principal("oauth")
                    let registration = try provider.deviceRegistration(pending)
                    let pair = GitHubDeviceFlow.Tokens(access: "ghu_fixture-secret", refresh: "ghr_fixture-secret",
                                                       expiresAt: now + 600, refreshExpiresAt: now + 3600)
                    let secret = try await GitHubAppOAuth.verify(pair, registration: registration,
                        account: pending, transport: peer.transport, check: {})
                    let account = try principal(try #require(secret.oauth?.verifiedSubject))
                    try await store.update {
                        try fixture.vault.stage(secret, for: account)
                        $0.components.connections[id] = try .encoding(account)
                        $0.components.areaMembers?[fixture.area.id, default: []].append(installation.uuidString)
                    }
                    let input: [String: CJ] = ["workspaceID": .id(account.workspace), "entry": .string("repository"),
                        "area": .id(fixture.area.id), "installation": .id(installation), "connection": .id(id)]
                    func manage(_ changes: [String: CJ] = [:], device: UUID? = nil) async throws -> CJ {
                        try await fixture.manage("githubRepositories", input.merging(changes) { _, new in new },
                                                 as: device ?? fixture.remote.id)
                    }

                    let reply = try await manage()
                    #expect(reply["status"] == .string("ok"))
                    #expect(reply["login"] == .string("fixture"))
                    #expect(reply["userID"] == .int(17))
                    let selected = GitHubAppRepository(userID: 17, appID: 518, installationID: 81, ownerID: 24,
                        repositoryID: 45, owner: "org", repo: "demo", scopes: ["pulls.read"])
                    #expect(try reply["repositories"] == .array([CJ.encoding(selected)]))
                    #expect(!(try String(decoding: JSONEncoder().encode(reply), as: UTF8.self)).contains(secret.access))
                    try peer.mode("unselected")
                    #expect(try await manage()["repositories"] == .array([]))
                    try peer.mode("other-user")
                    #expect(try await manage()["status"] == .string("denied"))
                    try peer.mode("limited")
                    #expect(try await manage()["status"] == .string("limit"))
                    let count = peer.events.count
                    for change: [String: CJ] in [["area": .id(fixture.second.id)], ["connection": .id(UUID())],
                        ["workspaceID": .id(UUID())], ["installation": .id(fixture.installation)],
                        ["entry": .string("other")], ["repositoryID": .int(45)]] {
                        await #expect(throws: (any Error).self) { try await manage(change) }
                    }
                    await #expect(throws: (any Error).self) { try await manage(device: UUID()) }
                    try await store.update { $0.accounts.links[id]?.paused = true }
                    await #expect(throws: (any Error).self) { try await manage() }
                    #expect(peer.events.count == count)
                }
            }
        }
    }
}
#endif
