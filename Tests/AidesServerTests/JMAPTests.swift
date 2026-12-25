#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct JMAPTests {
    private struct Peer {
        let root: URL
        let transport: ServiceTransport

        func scenario(_ value: String) throws {
            try Data(value.utf8).write(to: root.appending(path: "scenario"))
        }

        var posts: Int {
            let text = try? String(contentsOf: root.appending(path: "hits"), encoding: .utf8)
            return text?.split(separator: "\n").filter { $0.hasPrefix("POST ") }.count ?? 0
        }
    }

    private func loopback(_ body: (Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/jmap.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let peer = Peer(root: root, transport: ServiceTransport(loopbackTestAnchor: anchor, port: port))
        try peer.scenario("normal")
        try await body(peer)
    }

    @Test func discovery() async throws {
        try await loopback { peer in
            let subject = try await JMAPClient.verify(access: "fixture", transport: peer.transport, submission: true)
            #expect(subject == "A")
            await #expect(throws: ComponentAdapterError.denied) {
                try await JMAPClient.fixture(subject: "B", action: "read", scopes: ["mail.list"], transport: peer.transport)
            }
            for scenario in ["endpoint", "upload", "download", "shared", "scope", "submission"] {
                try peer.scenario(scenario)
                await #expect(throws: ComponentAdapterError.denied) {
                    try await JMAPClient.verify(access: "fixture", transport: peer.transport, submission: true)
                }
            }
            #expect(peer.posts == 0)
        }
    }

    @Test func readAndReferences() async throws {
        try await loopback { peer in
            let reader = try await JMAPClient.fixture(subject: "A", action: "read", scopes: ["mail.list"],
                                                      transport: peer.transport)
            let folders = try await reader.get(.mailbox, ids: nil, properties: ["id"])
            #expect(folders["list"] == .array([.object(["id": .string("m")])]))
            let pair = try await reader.queryAndGet(filter: ["inMailbox":.string("mail"), "notKeyword":.string("$seen")],
                                                     position: 2, limit: 50, properties: ["id","subject"])
            #expect(pair.0["queryState"] == .string("Q"))
            #expect(pair.1["list"] == .array([.object(["id":.string("m"),"subject":.string("Demo")])]))
            for mode in ["account","tag","extra","id"] {
                try peer.scenario(mode)
                await #expect(throws: ComponentAdapterError.invalid) {
                    try await reader.queryAndGet(filter: [:], position: 0, limit: 1, properties: ["id"])
                }
            }
            let count = peer.posts
            await #expect(throws: ComponentAdapterError.denied) {
                try await reader.get(.email, ids: ["m"], properties: ["id","bodyValues"], bodyBytes: 128)
            }
            await #expect(throws: ComponentAdapterError.denied) {
                try await reader.get(.identity, ids: nil, properties: ["id"])
            }
            for key in ["accountId","#ids","methodCalls","onSuccessDestroyEmail"] {
                await #expect(throws: ComponentAdapterError.denied) {
                    try await reader.query(filter: [key:.string("B")], position: 0, limit: 1)
                }
            }
            #expect(peer.posts == count)
        }
    }

    @Test func changes() async throws {
        try await loopback { peer in
            let reader = try await JMAPClient.fixture(subject: "A", action: "refresh",
                scopes: ["mail.sync","mail.list"], transport: peer.transport)
            for kind in [JMAPKind.mailbox, .email, .thread] {
                let result = try await reader.changePages(kind, since: "S")
                #expect(result.map { $0["newState"] } == [.string("T"), .string("U")])
            }
            try peer.scenario("expired")
            await #expect(throws: JMAPError.cannotCalculateChanges) {
                try await reader.changes(.email, since: "S")
            }
            try peer.scenario("loop")
            await #expect(throws: ServiceTransportError.pagination) {
                try await reader.changePages(.thread, since: "S")
            }
        }
    }

    private func writer(_ peer: Peer, action: String = "update", scopes: Set<String> = ["mail.organize"])
        async throws -> (JMAPClient, ServiceSession) {
        let host = try Host(environment: ["AIDES_DATA_DIR":peer.root.appending(path: UUID().uuidString).path])
        let store = try await AidesService(host: host).store
        let route = ServiceRoute(profile: "fastmail", operation: "change", action: action,
            origin: JMAPSession.origin, endpoint: .specialized, methods: ["oauth"], scopes: scopes,
            callers: ["view"], inputs: [], requiresResource: false)
        let binding = ComponentBinding(area: UUID(), component: "test", kind: .connector, entry: "mail")
        let request = HostRequest(input: .object([:]), operation: .null, execution: .null, settings: .null,
            action: action, capability: "service", caller: "view", profile: route.profile, binding: binding,
            device: UUID(), id: UUID(), target: nil, directory: nil, host: host, store: store, selector: nil,
            localModel: nil, conditional: nil, check: {}, credential: { nil })
        let session = ServiceSession(request, route: route, transport: peer.transport, account: nil, endpoint: nil)
        let client = try await JMAPClient.fixture(subject: "A", action: action, scopes: scopes, transport: peer.transport,
                                                session: session, check: { try await session.check() })
        return (client, session)
    }

    @Test func singleMutationAndErrors() async throws {
        try await loopback { peer in
            let patch: [String:CJ] = ["keywords/$seen": .bool(true)]
            for action in ["read","refresh","send","create"] {
                let (client, _) = try await writer(peer, action: action)
                await #expect(throws: ComponentAdapterError.denied) {
                    try await client.updateEmail(id: "m", state: "S", patch: patch)
                }
            }
            let (client, session) = try await writer(peer)
            for key in ["destroy","accountId","#ids","mailboxIds/b/c","keywords/$draft","keywords/$seen~1"] {
                await #expect(throws: ComponentAdapterError.denied) {
                    try await client.updateEmail(id: "m", state: "S", patch: [key:.bool(true)])
                }
            }
            #expect(peer.posts == 0)
            let result = try await client.updateEmail(id: "m", state: "S", patch: patch)
            #expect(result["newState"] == .string("T") && session.possibleMutation)
            await #expect(throws: ComponentAdapterError.denied) {
                try await client.updateEmail(id: "m", state: "S", patch: patch)
            }
            #expect(peer.posts == 1)
            for mode in ["conflict","refused","lost","extra","account"] {
                try peer.scenario(mode)
                let (other, record) = try await writer(peer)
                let count = peer.posts
                do {
                    _ = try await other.updateEmail(id: "m", state: "S", patch: patch)
                    Issue.record("Missing rejection")
                } catch JMAPError.rejected {
                    #expect(mode == "refused" && !record.possibleMutation)
                } catch ComponentAdapterError.conflict {
                    #expect(mode == "conflict" && !record.possibleMutation)
                } catch ComponentAdapterError.unknown {
                    #expect(["lost","extra","account"].contains(mode) && record.possibleMutation)
                }
                #expect(peer.posts == count + 1)
            }
        }
    }

    @Test func emptyCustomFolderOnly() async throws {
        try await loopback { peer in
            let (rename, _) = try await writer(peer, scopes: ["mail.folderRename"])
            let renamed = try await rename.renameMailbox(id: "m", state: "S", name: "新名称")
            #expect(renamed["newState"] == .string("T"))
            let (delete, _) = try await writer(peer, action: "delete", scopes: ["mail.folderDelete"])
            for mode in ["system","nonempty","child"] {
                try peer.scenario(mode)
                await #expect(throws: ComponentAdapterError.denied) {
                    try await delete.deleteMailbox(id: "m", state: "S")
                }
            }
            try peer.scenario("normal")
            await #expect(throws: ComponentAdapterError.conflict) {
                try await delete.deleteMailbox(id: "m", state: "stale")
            }
            let removed = try await delete.deleteMailbox(id: "m", state: "S")
            #expect(removed["destroyed"] == .array([.string("m")]))
        }
    }

    @Test func draftAndSubmission() async throws {
        try await loopback { peer in
            let (client, _) = try await writer(peer, action: "create", scopes: ["mail.draft"])
            let draft: [String:CJ] = [
                "mailboxIds":.object(["d":.bool(true)]), "keywords":.object(["$draft":.bool(true)]),
                "from":.array([.object(["email":.string("sender@example.test")])]), "subject":.string("Demo"),
                "to":.array([.object(["email":.string("recipient@example.test")])]),
                "textBody":.array([.object(["partId":.string("p"),"type":.string("text/plain")])]),
                "bodyValues":.object(["p":.object(["value":.string("Line 1\nLine 2")])])
            ]
            var injected = draft
            injected["subject"] = .string("title\r\nBcc: other@example.test")
            await #expect(throws: ComponentAdapterError.invalid) {
                try await client.createDraft(state: "S", email: injected)
            }
            await #expect(throws: ComponentAdapterError.denied) {
                try await client.submit(emailID: "m", identityID: "i", state: "S", draftMailbox: "d", sentMailbox: "s")
            }
            #expect(peer.posts == 0)
            let saved = try await client.createDraft(state: "S", email: draft)
            #expect(saved["created"]?["draft"]?["id"] == .string("m"))
            for mode in ["normal","filing","refused","lost"] {
                try peer.scenario(mode)
                let (sender, receipt) = try await writer(peer, action: "send", scopes: ["mail.send"])
                let n = peer.posts
                do {
                    let result = try await sender.submit(emailID: "m", identityID: "i", state: "S",
                                                         draftMailbox: "d", sentMailbox: "s")
                    #expect(["normal","filing"].contains(mode))
                    #expect(result.id == "sent" && result.filed == (mode == "normal"))
                } catch JMAPError.rejected {
                    #expect(mode == "refused" && !receipt.possibleMutation)
                } catch ComponentAdapterError.unknown {
                    #expect(mode == "lost" && receipt.possibleMutation)
                    await #expect(throws: ComponentAdapterError.unknown) {
                        try await sender.submit(emailID: "m", identityID: "i", state: "S",
                                                draftMailbox: "d", sentMailbox: "s")
                    }
                }
                #expect(peer.posts == n + 1)
            }
        }
    }

    @Test func attachmentScopeAndOrigin() async throws {
        try await loopback { peer in
            let payload = Data("test".utf8)
            let (reader, _) = try await writer(peer, action: "read", scopes: ["mail.attachment"])
            await #expect(throws: ComponentAdapterError.denied) { try await reader.upload(payload) }
            await #expect(throws: ComponentAdapterError.denied) {
                try await reader.download(blobID: "../escape", limit: 4)
            }
            let downloaded = try await reader.download(blobID: "blob", limit: 4)
            #expect(downloaded == payload)
            let (client, _) = try await writer(peer, action: "create", scopes: ["mail.attachment"])
            let uploaded = try await client.upload(payload)
            #expect(uploaded["blobId"] == .string("blob"))
            try peer.scenario("account")
            let (bad, _) = try await writer(peer, action: "create", scopes: ["mail.attachment"])
            await #expect(throws: ComponentAdapterError.unknown) { try await bad.upload(payload) }
            for mode in ["cross", "scopeblob"] {
                try peer.scenario(mode)
                let scoped = try await JMAPClient.fixture(subject: "A", action: "read",
                    scopes: ["mail.attachment"], transport: peer.transport)
                let log = peer.root.appending(path: "hits")
                let before = try Data(contentsOf: log)
                await #expect(throws: ComponentAdapterError.unavailable) {
                    try await scoped.download(blobID: "blob", limit: 4)
                }
                #expect(try Data(contentsOf: log) == before)
            }
        }
    }

    @Test func blobExtension() async throws {
        try await loopback { peer in
            try peer.scenario("blob")
            let reader = try await JMAPClient.fixture(subject: "A", action: "read",
                scopes: ["mail.attachment"], transport: peer.transport)
            let file = try await reader.download(blobID: "blob", limit: 2 << 20)
            #expect(file.count == (1 << 20) + 4 && file.suffix(4) == Data("tail".utf8))
            #expect(peer.posts == 2)
            try peer.scenario("short")
            await #expect(throws: ComponentAdapterError.invalid) {
                try await reader.download(blobID: "blob", limit: 2 << 20)
            }
        }
    }

    @Test func permissionsAndThrottling() async throws {
        try await loopback { peer in
            try peer.scenario("readonly")
            let (client, record) = try await writer(peer)
            await #expect(throws: ComponentAdapterError.denied) {
                try await client.updateEmail(id: "m", state: "S", patch: ["keywords/$seen": .bool(true)])
            }
            #expect(!record.possibleMutation && peer.posts == 0)
            try peer.scenario("body")
            let reader = try await JMAPClient.fixture(subject: "A", action: "read", scopes: ["mail.body"],
                                                      transport: peer.transport)
            await #expect(throws: ComponentAdapterError.denied) {
                try await reader.query(filter: [:], position: 0, limit: 50)
            }
            _ = try await reader.get(.email, ids: ["m"], properties: ["id","bodyStructure","bodyValues"],
                                     bodyBytes: 1024)
            try peer.scenario("throttle")
            await #expect(throws: JMAPError.rateLimited(35)) {
                try await reader.get(.email, ids: ["m"], properties: ["id"])
            }
            let (other, receipt) = try await writer(peer)
            await #expect(throws: JMAPError.rateLimited(35)) {
                try await other.updateEmail(id: "m", state: "S", patch: ["keywords/$seen": .bool(true)])
            }
            #expect(!receipt.possibleMutation && peer.posts == 3)
        }
    }

    @Test func revocationDuringTLSStopsBeforeRequestHeaders() async throws {
        try await loopback { peer in
            let (_, record) = try await writer(peer)
            let client = try await JMAPClient.fixture(subject: "A", action: "update", scopes: ["mail.organize"],
                                                      transport: peer.transport, session: record) {
                if record.possibleMutation { throw ComponentAdapterError.denied }
            }
            await #expect(throws: ComponentAdapterError.denied) {
                try await client.updateEmail(id: "m", state: "S", patch: ["keywords/$seen": .bool(true)])
            }
            #expect(!record.possibleMutation && peer.posts == 0)
        }
    }

    @Test func lateRevocation() async throws {
        try await loopback { peer in
            let (_, record) = try await writer(peer)
            let client = try await JMAPClient.fixture(subject: "A", action: "update", scopes: ["mail.organize"],
                                                      transport: peer.transport, session: record) {
                if peer.posts > 0 { throw ComponentAdapterError.conflict }
            }
            await #expect(throws: ComponentAdapterError.unknown) {
                try await client.updateEmail(id: "m", state: "S", patch: ["keywords/$seen": .bool(true)])
            }
            #expect(record.possibleMutation && peer.posts == 1)
            await #expect(throws: ComponentAdapterError.unknown) { try await record.check() }
        }
    }
}
#endif
