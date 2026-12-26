#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class GitHubTestBundle {}

/// Real package + runner, real workspace vault and real loopback TLS. Only
/// the official provenance row, reviewed public registration and GitHub peer
/// are synthetic. No fallback to the general-purpose HTTP transport is valid.
struct GitHubServiceIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_GITHUB_ZIP"] != nil))
    func selectedAppGrantOperatesOnlyOnCurrentRepository() async throws {
        let file = try #require(ProcessInfo.processInfo.environment["AIDES_GITHUB_ZIP"])
        let archive = try ComponentArchive.unpack(Data(contentsOf:URL(fileURLWithPath:file)))
        try await GitHubAppAPITests().isolated { peer in
            try await GitHubAppOAuth.$reviewed.withValue(GitHubSelectionTests.registration) {
                let provider = try GitHubAppOAuth.profile()
                let coordinator = OAuthCoordinator(providers:[provider],transport:peer.transport)
                try await OAuthCoordinator.$current.withValue(coordinator) {
                    let f = try await AccountFixture(peer.root.appending(path:"workspace"))
                    let store = f.service.store
                    let installation = try await store.update { state in
                        let registry = ComponentRegistry(workspace:f.service.host.directory)
                        try registry.install(archive,state:&state)
                        let package = try #require(state.installed?.values.first { $0.manifest.id == "github" })
                        let id = try #require(package.installation)
                        state.installed?[id.uuidString]?.digest = package.source
                        state.installed?[id.uuidString]?.github = .init(repository:"Aides-Project/comp-github",
                            ownerID:OfficialCatalog.ownerID,repositoryID:1499018149,version:package.manifest.version,digest:package.source)
                        state.components.areaMembers?[f.area.id,default:[]].append(id.uuidString)
                        return id
                    }
                    let state = await store.snapshot()
                    let id = UUID(), generation = UUID()
                    func principal(_ subject:String) throws -> HostAccount {
                        try HostAccount(registration:.object(["installation":.id(installation),"entry":.string("repository"),
                            "hostCapabilities":HostCapability.advertisement,
                            "name":.string("Unverified label"),"origin":.string(GitHubAppOAuth.origin),
                            "declaration":.string("account"),"subject":.string(subject),"method":.string("oauth"),
                            "scopes":.array(GitHubAppOAuth.scopes.sorted().map(CJ.string))]),
                            id:id,generation:generation,owner:f.owner.id,state:state,oauth:true)
                    }
                    let account = try principal("17")
                    let pending = try principal("oauth")
                    let now = Int(Date.now.timeIntervalSince1970)
                    let pair = GitHubDeviceFlow.Tokens(access:"ghu_fixture-secret",refresh:"ghr_fixture-secret",
                                                       expiresAt:now+600,refreshExpiresAt:now+3600)
                    let secret = try await GitHubAppOAuth.verify(pair,registration:provider.deviceRegistration(pending),
                        account:pending,transport:peer.transport,check:{})
                    try await store.update { current in
                        try f.vault.stage(secret,for:account)
                        current.components.connections[id] = try .encoding(account)
                    }
                    let selected = try CJ.encoding(GitHubSelectionTests.repo)
                    let connection:[String:CJ] = ["installation":.id(installation),"entry":.string("repository"),
                        "kind":.string("connector"),"area":.id(f.area.id),"resources":.array([.string("org/demo")]),
                        "connection":.id(id),"githubRepository":selected,
                        "operations":.array(["open-pulls","pull-page","inspect","checks","comments","post"].map(CJ.string))]
                    func bind(_ changes:[String:CJ] = [:]) async throws {
                        _ = try await f.manage("bind",["binding":.object(connection.merging(changes) { _,v in v })],as:f.remote.id)
                    }
                    await #expect(throws:(any Error).self) { try await bind(["area":.id(f.second.id)]) }
                    await #expect(throws:(any Error).self) { try await bind(["githubRepository":.null]) }
                    try peer.mode("unselected")
                    await #expect(throws:(any Error).self) { try await bind() }
                    try peer.mode("ok")
                    try await bind()
                    let connector = try #require(await store.snapshot().bindings?.last)
                    #expect(await store.snapshot().components.settings[connector.id]?["githubRepository"] == selected)
                    _ = try await f.manage("bind",["binding":.object(["installation":.id(installation),"area":.id(f.area.id),
                        "kind":.string("view"),"entry":.string("pulls"),"connector":.id(connector.id),
                        "configuration":.object(["resource":.string("org/demo")])])],as:f.remote.id)
                    let page = try #require(await store.snapshot().bindings?.last)
                    try await exercise(f,page:page,peer:peer)
                }
            }
        }
    }

    private func exercise(_ f:AccountFixture,page:ComponentBinding,peer:GitHubAppAPITests.Peer) async throws {
        let package = try #require(await f.service.store.snapshot().installed?[page.component])
        let version = try #require(package.definition(page)?["presentationVersion"])
        let definition = package.definitions?["connector/repository.json"]
        let operations = try #require(definition?["operations"]?.list)
        let post = try #require(operations.first { $0["id"] == .string("post") })
        let isLegacy = try PackageContract.precedes(package.manifest.minAidesVersion ?? "0.5.0","0.8.0")
        var descriptor = try #require(post.objectValue)
        var execution = try #require(post["execution"]?.objectValue)
        execution["resourceFields"] = .array([.string("repo"),.string("owner")])
        descriptor["execution"] = .object(execution)
        #expect(throws:ComponentAdapterError.denied) { try GitHubOperation(.object(descriptor),package:package) }
        execution["resourceFields"] = nil
        descriptor["execution"] = .object(execution)
        #expect(((try? GitHubOperation(.object(descriptor),package:package)) == .post) == isLegacy)
        let split = operations.first(where:{ $0["id"] == .string("inspect") })?["input"]?["properties"]?["headSource"] != nil
        let requiresHead = post["input"]?["required"]?.strings.contains("sha") == true
        let runner = Bundle(for:GitHubTestBundle.self).bundleURL.deletingLastPathComponent().appending(path:"AidesComponentRunner")
        let delivery = ComponentDelivery(transport:{ _ in
            Issue.record("An App credential entered generic HTTP")
            throw ComponentAdapterError.denied
        },testRunnerURL:runner)
        let headSHA = String(repeating:"a",count:40)
        let base = "/repos/org/demo"
        let pull = CJ.object(["id":.int(88),"number":.int(2),"title":.string("fixture"),
            "head":.object(["sha":.string(headSHA),"repo":.object(["id":.int(45)])]),"state":.string("open"),
            "base":.object(["repo":.object(["id":.int(45),"owner":.object(["id":.int(24)]),"full_name":.string("org/demo")])])])
        let comment = CJ.object(["id":.int(9),"user":.object(["id":.int(17),"login":.string("fixture")]),
            "body":.string("Test approved."),"issue_url":.string("https://api.github.com\(base)/issues/2"),
            "html_url":.string("https://github.com/org/demo/pull/2#issuecomment-9")])
        let checksQuery = split ? "?page=1&per_page=10" : ""
        let replies:[String:CJ] = [
            "GET \(base)/pulls?state=open&page=1&per_page=10":.object(["body":.array([pull])]),
            "GET \(base)/pulls/2":.object(["body":pull]),
            "GET \(base)/issues/2/comments?page=1&per_page=20":.object(["body":.array([comment])]),
            "GET \(base)/commits/\(headSHA)/check-runs\(checksQuery)":.object(["body":.object([
                "total_count":.int(1),"check_runs":.array([.object(["name":.string("CI"),"conclusion":.string("success")])])])]),
            "POST \(base)/issues/2/comments":.object(["status":.int(201),"body":comment,
                "expected":.object(["body":.string("Test approved.")])])]
        try JSONEncoder().encode(replies).write(to:peer.root.appending(path:"responses.json"))
        let common:[String:CJ] = ["area":.id(f.area.id),"binding":.id(page.id),"version":.int(page.version),
                                  "presentationVersion":version,"hostCapabilities":HostCapability.advertisement]
        func request(_ operation:String,resource:String = "org/demo") async throws -> CJ {
            let read = operation == "open-pulls"
            var args:[String:CJ] = ["resource":.string(resource)]
            if read { args["state"] = .string("open"); args["limit"] = .int(15) }
            else {
                args["number"] = .int(2)
                if operation != "post" || requiresHead { args["sha"] = .string(headSHA) }
            }
            if operation == "post" { args["body"] = .string("Test approved.") }
            let payload = common.merging(["action":.string("invoke"),"operation":.string(operation),"requestID":.id(UUID()),
                "source":.string("pulls"),"readOnly":.bool(read),"input":.object(args)]) { _,v in v }
            return try await f.service.invokePage(.object(payload),device:f.remote.id,delivery:delivery)
        }
        func approve(_ row:CJ) async throws -> CJ {
            let id = try row.identifier("approval")
            let payload = common.merging(["action":.string("approve"),"approval":.id(id),"allow":.bool(true)]) { _,v in v }
            return try await f.service.invokePage(.object(payload),device:f.remote.id,delivery:delivery)
        }
        let list = try await request("open-pulls")
        #expect(list["data"]?["items"]?.list.first?["number"] == .int(2))
        await #expect(throws:(any Error).self) { try await request("open-pulls",resource:"other/demo") }
        let details = try await approve(request("inspect"))
        #expect(details["data"]?["items"]?.list.map { $0["detail"]?.text } == ["success","Test approved."])
        if split {
            try peer.mode("no-checks")
            let discussion = try await approve(request("inspect"))
            #expect(discussion["data"]?["checksStatus"] == .string("denied"))
            #expect(discussion["data"]?["commentsStatus"] == .string("ok"))
            try peer.mode("ok")
        }
        // Live membership and permissions can change while the user reviews a comment.
        for mode in ["other-user", "revoked", "suspended", "uninstalled", "unselected", "reused", "read-only", "lost-write"] {
            try peer.mode("ok")
            let pending = try await request("post")
            #expect(pending["review"]?["account"] == .string("@fixture · 17"))
            #expect(pending["review"]?["target"]?.text.contains(headSHA) == true)
            try peer.mode(mode)
            await #expect(throws:(any Error).self, Comment(rawValue: mode)) { try await approve(pending) }
            #expect(!peer.events.contains(where: { $0.hasPrefix("POST") }))
        }
        try peer.mode("lost-write")
        await #expect(throws:(any Error).self) { try await request("post") }
        try peer.mode("unselected")
        await #expect(throws:(any Error).self) { try await request("open-pulls") }
        #expect(!peer.events.contains(where:{ $0.hasPrefix("POST") }))
        try peer.mode("ok")
        let approved = try await request("post")
        let result = try await approve(approved)
        #expect(result["data"]?["data"]?["id"] == .int(9))
        await #expect(throws:(any Error).self) { try await approve(approved) }
        #expect(peer.events.filter { $0.hasPrefix("POST") }.count == 1)

        // Even an exact earlier match cannot prove which POST created it.
        // A failed response must not permit an automatic or fresh-ID replay.
        var uncertain = replies
        uncertain["POST \(base)/issues/2/comments"] = .object(["status":.int(503),"body":.object([:]),
            "expected":.object(["body":.string("Test approved.")])])
        try JSONEncoder().encode(uncertain).write(to:peer.root.appending(path:"responses.json"))
        let attempt = try await request("post")
        let key = try attempt.identifier("approval")
        await #expect(throws:(any Error).self) { try await approve(attempt) }
        let receipt = await f.service.store.snapshot().components.receipts[key]
        #expect(receipt?["status"] == .string("unknown"))
        #expect(receipt?["githubMatch"] == .bool(true))
        await #expect(throws:(any Error).self) { try await approve(attempt) }
        await #expect(throws:(any Error).self) { try await request("post") }
        #expect(peer.events.filter { $0.hasPrefix("POST") }.count == 2)
    }
}
#endif
