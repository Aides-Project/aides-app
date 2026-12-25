#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private extension VercelOAuthTests.Client {
    func bind(_ account: HostAccount, resources: [String], operations: [String]) async throws -> VercelPage {
        let binding = try await fixture.service.store.update { state in
            try state.saveBinding(.object([
                "area":.id(fixture.area.id),"installation":.id(installation),"kind":.string("connector"),
                "entry":.string("vercel"),"connection":.id(account.id),"resources":.array(resources.map(CJ.string)),
                "eligible":.bool(true),"manual":.bool(false),
                "operations":.array(operations.map(CJ.string))]),registry:fixture.registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object([
                "area":.id(fixture.area.id),"installation":.id(installation),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(source.id)]),registry:fixture.registry)
            return try #require(state.bindings?.last)
        }
        return VercelPage(fixture:fixture,installation:installation,account:account.id,resource:resources[0],page:binding)
    }

    var delivery: ComponentDelivery {
        ComponentDelivery(testHostHandler: { try await ServiceHost.execute($0,transport:fixture.transport) })
    }
}

struct VercelSelectionTests {
    let project = "team_alpha/prj_Example"
    let domain = "team_alpha/prj_Example/alpha.test"

    @Test func strictSelection() {
        #expect(VercelSelection(project)?.domain == nil && VercelSelection(project)?.team == "team_alpha")
        #expect(VercelSelection(domain)?.domain == "alpha.test")
        for id in ["owner/prj_Example", "team_foo/test", project + "/", project + "//", project + "/Alpha.test",
                   project + "/alpha.test.", project + "/alpha..test", project + "/-alpha.test", project + "/a-.test",
                   project + "/*.test", domain + ":443", domain + "/etc", domain + "?teamId=x",
                   project + "/127.0.0.1", project + "/" + String(repeating:"a",count:64) + ".test"] {
            #expect(VercelSelection(id) == nil)
        }
        #expect(ComponentOAuthService.required(entry:"alias",declaration:"alias",origin:"https://vercel.com"))
        #expect(ComponentOAuthService.required(entry:"alias",declaration:"alias",origin:"https://a.test",
                                               endpoint:"https://VERCEL.COM.:443/api"))
    }

    @Test func singleResourceAndLocalScopesCheckedBeforeDelivery() async throws {
        try await VercelOAuthTests().run { client in
            let account = try await client.connect(scopes:["project.read"])
            let before = try client.fixture.calls()
            for (resources,operations) in [([domain],["project"]),([project],["domains"]),([project],["deployments"]),
                                           ([project,domain],["project"]),([project],["refresh"])] {
                await #expect(throws:ComponentAdapterError.denied) {
                    try await client.bind(account,resources:resources,operations:operations)
                }
            }
            let page = try await client.bind(account,resources:[project],operations:["project"])
            await #expect(throws:(any Error).self) { try await page.call("domains",delivery:client.delivery) }
            #expect(try client.fixture.calls() == before)
            #expect(try await page.call("project",delivery:client.delivery)["project"] == .string("sample"))
        }
    }

    @Test func onlyInteractiveBindingsSurviveAndReceiptChangesBlockUse() async throws {
        try await VercelOAuthTests().run { client in
            let account = try await client.connect()
            let f = client.fixture
            let before = try f.calls()
            await #expect(throws:ComponentAdapterError.denied) {
                try await client.bind(account,resources:[project],operations:["project","project"])
            }
            // A domain-qualified target can still be used for project reads.
            let page = try await client.bind(account,resources:[domain],operations:["project"])
            let saved = await f.service.store.snapshot()
            let source = try #require(saved.bindings?.first { $0.kind == .connector })
            #expect(source.manual && !source.eligible)
            #expect(page.page.manual && !page.page.eligible)
            await #expect(throws:ComponentAdapterError.denied) {
                try await f.service.store.update { state in
                    try state.saveBinding(.object(["installation":.id(client.installation),"area":.id(f.area.id),
                        "kind":.string("widget"),"entry":.string("recent"),"connector":.id(source.id)]),registry:f.registry)
                }
            }
            try await f.service.store.update { state in
                state.installed?[client.installation.uuidString]?.github = nil
            }
            #expect(try await client.discover()["availability"] == .string("untrustedComponent"))
            await #expect(throws:ComponentAdapterError.denied) { try await client.credential(account) }
            await #expect(throws:(any Error).self) { try await page.call("project",delivery:client.delivery) }
            #expect(try f.calls() == before)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_VERCEL_ARCHIVE"] != nil))
    func packagedInteractiveReadsAndDeniedBackgroundBindings() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_VERCEL_ARCHIVE"])
        let archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path)))
        try await VercelTests().fixture { f in
            let installation = try await f.installFixture(official:true,reviewedArchive:archive)
            let workspace = try #require(await f.service.store.snapshot().workspaceID)
            let client = VercelOAuthTests.Client(fixture:f,installation:installation,workspace:workspace)
            try await VercelOAuth.$reviewed.withValue(VercelOAuthTests.registration) {
                let coordinator = OAuthCoordinator(transport:f.transport)
                try await OAuthCoordinator.$current.withValue(coordinator) {
                    let account = try await client.connect()
                    let page = try await client.bind(account,resources:[domain],operations:["project","domains"]).page
                    let saved = await f.service.store.snapshot()
                    let source = try #require(saved.bindings?.first { $0.kind == .connector })
                    let before = try f.calls()
                    for (kind,entry) in [("skill","diagnose"),("widget","recent")] {
                        await #expect(throws:ComponentAdapterError.denied) {
                            try await f.service.store.update { state in
                                try state.saveBinding(.object(["installation":.id(installation),"area":.id(f.area.id),
                                    "kind":.string(kind),"entry":.string(entry),"connector":.id(source.id)]),registry:f.registry)
                            }
                        }
                    }
                    #expect(try f.calls() == before)
                    for op in ["project","domains"] {
                        let id = UUID()
                        func request(_ action: String) async throws -> CJ {
                            try await f.service.invokePage(.object(["binding":.id(page.id),"area":.id(page.area),
                                "version":.int(page.version),"action":.string(action),"operation":.string(op),
                                "requestID":.id(id),"approval":.id(id),"allow":.bool(true),
                                "input":.object(["resource":.string(domain)]),"hostCapabilities":HostCapability.advertisement,
                                "presentationVersion":.int(4),"readOnly":.bool(false)]),device:f.remote.id,delivery:client.delivery)
                        }
                        let pending = try await request("invoke")
                        try #require(pending["status"] == .string("waiting"))
                        let result = try await request("approve")
                        #expect(result["data"]?["project"] == .string("sample"))
                        #expect(result["data"]?["items"]?.list.count == 1)
                        if op == "domains" {
                            #expect(result["data"]?["items"]?.list.first?["name"] == .string("alpha.test"))
                        }
                    }
                    #expect(try f.calls().filter { $0.hasPrefix("GET ") }.count == 5)
                }
            }
        }
    }

    @Test func verifyMemberProjectAndExactDomainOnEveryRead() async throws {
        try await VercelOAuthTests().run { client in
            let f = client.fixture
            let account = try await client.connect()
            await #expect(throws:ComponentAdapterError.denied) {
                try await client.bind(account,resources:[project],operations:["domains"])
            }
            let page = try await client.bind(account,resources:[domain],operations:["project","domains"])
            let result = try await page.call("domains",delivery:client.delivery)
            #expect(result["items"]?.list.first?["name"] == .string("alpha.test"))
            #expect(result["items"]?.list.first?["verified"] == .bool(true))
            #expect(result["next"] == nil)
            let before = try f.calls()
            #expect(Array(before.suffix(3)) == ["GET /v2/teams/team_alpha","GET /v9/projects/prj_Example",
                                                "GET /v9/projects/prj_Example/domains/alpha.test"])
            for input: [String:CJ] in [["resource":.string(project + "/beta.test")],["cursor":.string("123")]] {
                await #expect(throws:ComponentAdapterError.denied) {
                    try await page.call("domains",input,delivery:client.delivery)
                }
            }
            #expect(try f.calls() == before)
            for mode in ["pending","wrongUser","wrongTeam","otherTeam","otherProject","wrongDomain","badDomain"] {
                try f.mode(mode)
                await #expect(throws:ComponentAdapterError.denied) { try await page.call("domains",delivery:client.delivery) }
            }
            try f.mode("unverified")
            #expect(try await page.call("domains",delivery:client.delivery)["items"]?.list.first?["verified"] == .bool(false))
            for (mode,status) in [("restrictedDomain","restricted"),("429","rateLimited")] {
                try f.mode(mode)
                #expect(try await page.call("domains",delivery:client.delivery)["status"] == .string(status))
            }
        }
    }
}
#endif
