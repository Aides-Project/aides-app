#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension AccountProbeTests {
    struct Registered {
        let fixture: AccountFixture
        let gateway: OperationGateway
        let id: UUID
        let request: [String:CJ]
        let transport: ServiceTransport

        init(_ profile: String, peer: Peer, scope: String? = nil, overrides: [String:CJ] = [:]) async throws {
            let f = try await AccountFixture(peer.root.appending(path:UUID().uuidString))
            fixture = f
            let registry = ComponentRegistry(workspace:f.service.host.directory)
            gateway = OperationGateway(registry:registry)
            transport = peer.transport
            let origin: String
            let subject: String
            let permission: String
            var endpoint: String?
            switch profile {
            case "github":
                origin = "https://api.github.com"
                subject = ""
                permission = ""
            case "cloudflare":
                origin = "https://api.cloudflare.com"
                subject = String(repeating:"a",count:32)
                permission = "zone.read"
            case "notion":
                origin = "https://api.notion.com"
                subject = "a9c80606-d8fa-4ca4-b1ca-c1e75baf4afe"
                permission = "content.read"
            case "webdav":
                origin = "https://webdav.invalid"
                endpoint = "https://origin.test/root/"
                subject = "me"
                permission = "dav.list"
            case "imap","smtp":
                origin = "https://" + profile + ".invalid"
                endpoint = profile == "imap" ? "imaps://origin.test:993" : "smtps://origin.test:465"
                subject = "me@example.test"
                permission = profile == "imap" ? "mail.list" : "mail.send"
            default:
                origin = profile == "icloud" ? "https://imap.mail.me.com" : "https://smtp.mail.me.com"
                subject = "sender@icloud.com"
                permission = profile == "icloud" ? "mail.list" : "mail.send"
            }
            let manifest = #"""
            {"id":"probe","name":"Probe","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
             "connectors":[{"id":"\#(profile)","name":"Check","entry":"connector/check.json"}]}
            """#
            let execution = profile == "github"
                ? #"{"adapter":"http","method":"GET","url":"https://api.github.com/repos/list"}"#
                : #"{"adapter":"host","capability":"service","action":"read","version":1,"profile":{"id":"\#(profile)"}}"#
            let connector = #"""
            {"connections":[{"id":"\#(profile)","origin":"\#(origin)"}],
             "operations":[{"id":"list","connection":"\#(profile)","name":"List","input":{"type":"object"},"output":{"type":"object"},
                "availability":["view"],"effects":["read","outbound"],"execution":\#(execution)}]}
            """#
            let files = ["component.json":Data(manifest.utf8),"connector/check.json":Data(connector.utf8)]
            // Optionally exercise the unmodified component archives with the
            // same isolated accounts and TLS peers as the in-tree contracts.
            let installation: UUID
            let entry: String
            if let directory = ProcessInfo.processInfo.environment["AIDES_TEST_PROBE_ARCHIVES"] {
                let component = ["imap","smtp","icloud","icloudsmtp"].contains(profile) ? "email" : profile
                let url = URL(filePath:directory).appending(path:component + ".zip")
                let archive = try ComponentArchive.unpack(Data(contentsOf:url))
                installation = try await f.service.installFixtureArchive(archive, as: f.owner.id)
                let installed = await f.service.store.snapshot().installed?[installation.uuidString]
                try #require(installed?.manifest.id == component)
                entry = profile == "github" ? "repository" : profile
            } else {
                let archive = LocalImport(source:"test",files:files)
                entry = profile
                installation = try await f.service.store.update { state in
                    try registry.install(archive,state:&state)
                    return try #require(state.installed?.values.first { $0.manifest.id == "probe" }?.installation)
                }
            }
            let workspace = try #require(await f.service.store.snapshot().workspaceID)
            var fields: [String:CJ] = ["installation":.id(installation),"entry":.string(entry),"name":.string("Sample"),
                "workspaceID":.id(workspace),"origin":.string(origin),"secret":.string("fixture")]
            if profile != "github" {
                fields["method"] = .string(["notion","cloudflare"].contains(profile) ? "token" : "appPassword")
                fields["subject"] = .string(subject)
                fields["declaration"] = .string(profile)
                fields["scopes"] = .array([.string(scope ?? permission)])
                fields["endpoint"] = endpoint.map(CJ.string)
            }
            fields.merge(overrides) { _, replacement in replacement }
            id = try await f.manage("connect",fields,as:f.remote.id).identifier("connection")
            let state = await f.service.store.snapshot()
            request = ["action":.string("probeAccount"),"connection":.id(id),"workspaceID":.id(workspace),
                       "revision":.int(state.contextRevision ?? 0),"hostCapabilities":HostCapability.advertisement]
        }

        func run(_ changes: [String:CJ] = [:], device: UUID? = nil) async throws -> CJ {
            try await gateway.probeAccount(.object(request.merging(changes) { _,v in v }),
                device:device ?? fixture.remote.id,service:fixture.service,transport:transport)
        }
    }

    @Test func manualConnectionsRejectReservedRoutesAndCrossPurposeScopesBeforeNetwork() async throws {
        try await isolated { peer in
            for profile in ["imap", "smtp"] {
                let scheme = profile == "imap" ? "imaps" : "smtps"
                for host in ["outlook.office365.com", "smtp-mail.outlook.com", "imap.fastmail.com", "smtp.gmail.com"] {
                    await #expect(throws: (any Error).self) {
                        try await Registered(profile, peer: peer, overrides: ["endpoint":.string("\(scheme)://\(host):993")])
                    }
                }
                await #expect(throws: (any Error).self) {
                    try await Registered(profile, peer: peer, overrides: ["subject":.string("test@Outlook.com")])
                }
            }
            for profile in ["imap", "icloud", "smtp", "icloudsmtp"] {
                await #expect(throws: (any Error).self) {
                    try await Registered(profile, peer: peer, overrides: ["scopes":.array([.string("mail.list"), .string("mail.send")])])
                }
            }
            for scopes in [["dav.list", "dav.cloud"], ["dav.list", "dav.replace"], ["dav.list", "mail.list"]] {
                await #expect(throws: (any Error).self) {
                    try await Registered("webdav", peer: peer, overrides: ["scopes":.array(scopes.map(CJ.string))])
                }
            }
            await #expect(throws: (any Error).self) {
                try await Registered("notion", peer: peer, overrides: ["secret":.string("synthetic invalid")])
            }
            let receiver = try await Registered("icloud", peer: peer)
            let fields: [String:CJ] = ["connection":.id(receiver.id), "workspaceID":try #require(receiver.request["workspaceID"]),
                "secret":.string(String(repeating:"x", count:1025)), "scopes":.array([.string("mail.list")])]
            await #expect(throws: (any Error).self) {
                try await receiver.fixture.manage("rotateAccount",fields,as:receiver.fixture.remote.id)
            }
            #expect(peer.events.isEmpty)
            // Rotation failed before replacing the original credential or retiring the grant.
            try peer.mode("icloud")
            #expect(try await receiver.run() == .object(["status":.string("verified")]))
        }
    }

    @Test func authenticatedManagementProjectsOnlyTheResult() async throws {
        try await isolated { peer in
            for profile in ["github","cloudflare","notion","webdav","imap","smtp","icloud","icloudsmtp"] {
                let account = try await Registered(profile,peer:peer)
                let revision = await account.fixture.service.store.snapshot().contextRevision
                try peer.mode(profile)
                #expect(try await account.run() == .object(["status":.string("verified")]))
                let after = await account.fixture.service.store.snapshot()
                #expect(after.contextRevision == revision)
                #expect(after.components.mail?.submissions.isEmpty != false)
            }
            try await peer.wait { peer.events.count == 16 }
            #expect(peer.events.filter { $0 == "request" }.count == 4)
            #expect(peer.events.filter { $0 == "login-only" }.count == 4)
        }
    }

    @Test func cloudflareChecksTheGrantedAccountOnly() async throws {
        try await isolated { peer in
            let account = try await Registered("cloudflare",peer:peer,scope:"account.read")
            try peer.mode("cloudflare-account")
            #expect(try await account.run() == .object(["status":.string("verified")]))
            try peer.mode("cloudflare-account-mismatch")
            #expect(try await account.run() == .object(["status":.string("rejected")]))
        }
    }

    @Test func rejectedCredentialsAndUntrustedResponses() async throws {
        try await isolated { peer in
            let scenarios = ["github-deny":"rejected","github-redirect":"failed","github-limit":"failed",
                             "github-invalid":"failed","notion-wrong":"rejected","cloudflare-expired":"rejected",
                             "notion-personal":"rejected","imap-deny":"rejected","smtp-deny":"rejected"]
            for (mode,expected) in scenarios {
                let account = try await Registered(String(mode.prefix(while:{ $0 != "-" })),peer:peer)
                try peer.mode(mode)
                #expect(try await account.run(device:account.fixture.owner.id) == .object(["status":.string(expected)]))
            }
            try await peer.wait { peer.events.count == scenarios.count * 2 }
            #expect(peer.events.filter { $0 == "connect" }.count == scenarios.count)
        }
    }

    @Test func legacyGitHubCredentialsStillRequireTheExactOrigin() async throws {
        try await isolated { peer in
            let account = try await Registered("github",peer:peer)
            let f = account.fixture
            try peer.mode("github")
            let id = UUID()
            let snapshot = await f.service.store.snapshot()
            let source = try #require(snapshot.components.connections[account.id]?.objectValue)
            let row = source.filter { ["installation","entry","name","origin"].contains($0.key) }
                .merging(["id":.id(id)]) { _,v in v }
            try f.service.host.saveAPIKey("fixture",for:id)
            try await f.service.store.update { $0.components.connections[id] = .object(row) }
            #expect(try await account.run(["connection":.id(id)]) == .object(["status":.string("verified")]))
            let wrong = row.merging(["origin":CJ.string("https://origin.test")]) { _,v in v }
            try await f.service.store.update { $0.components.connections[id] = .object(wrong) }
            #expect(try await account.run(["connection":.id(id)]) == .object(["status":.string("unavailable")]))
            #expect(peer.events.filter { $0 == "connect" }.count == 1)
        }
    }

    @Test func blockedBeforeConnecting() async throws {
        try await isolated { peer in
            try peer.mode("github")
            let account = try await Registered("github",peer:peer)
            for fields in [["action":CJ.string("accountStatus")],["workspaceID":.id(UUID())],["revision":.int(-1)],
                           ["endpoint":.string("https://origin.test")],["secret":.string("other")],
                           ["connection":.id(UUID())],["owner":.id(account.fixture.owner.id)]] {
                await #expect(throws:(any Error).self) { try await account.run(fields) }
            }
            await #expect(throws:(any Error).self) { try await account.run(device:UUID()) }
            let insufficient = try await Registered("cloudflare",peer:peer,scope:"dns.write")
            #expect(try await insufficient.run() == .object(["status":.string("unavailable")]))
            let missing = try await Registered("imap",peer:peer)
            let state = await missing.fixture.service.store.snapshot()
            let generation = try #require(state.components.connections[missing.id]?["generation"]?.uuid)
            try missing.fixture.vault.remove(generation)
            #expect(try await missing.run() == .object(["status":.string("unavailable")]))
            #expect(peer.events.isEmpty)
        }
    }

    @Test func revocationDuringMailHandshakeWithholdsAuthentication() async throws {
        try await isolated { peer in
            let account = try await Registered("smtp",peer:peer)
            try peer.mode("smtp-gate")
            let task = Task { try await account.run() }
            try await peer.wait { FileManager.default.fileExists(atPath:peer.root.appending(path:"waiting").path) }
            _ = try await account.fixture.service.revoke(account.fixture.remote.id)
            try Data().write(to:peer.root.appending(path:"resume"))
            await #expect(throws:(any Error).self) { try await task.value }
            try await peer.wait { peer.events.contains("withheld") }
        }
    }

    @Test func rotationDiscardsLateConfirmation() async throws {
        try await isolated { peer in
            let account = try await Registered("github",peer:peer)
            try peer.mode("github-gate")
            let task = Task { try await account.run() }
            try await peer.wait { FileManager.default.fileExists(atPath:peer.root.appending(path:"waiting").path) }
            _ = try await account.fixture.manage("rotateAccount",["connection":.id(account.id),
                "workspaceID":try #require(account.request["workspaceID"]),"secret":.string("other")])
            try Data().write(to:peer.root.appending(path:"resume"))
            await #expect(throws:(any Error).self) { try await task.value }
            #expect(peer.events.filter { $0 == "request" }.count == 1)
        }
    }
}
#endif
