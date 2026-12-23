#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthServiceReadTests {
    @Test func authorizedViewAndLiveProfileLease() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/loopback.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path, "oauth-read"]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let transport = ServiceTransport(loopbackTestAnchor: try Data(contentsOf: root.appending(path: "ca.der")), port: port)
        let signer = OAuthDeliveryTests.Signer()
        let keys = signer.keys
        try await OAuthDelivery.$testKeys.withValue(keys) {
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport: transport)) {
                let f = try await AccountFixture(root.appending(path: "workspace"))
                let service = f.service
                let workspace = try #require(await service.store.snapshot().workspaceID)
                let package = try await OAuthChannelTests.install(signer, service: service, device: f.remote.id)
                let installation = try #require(package.installation)
                let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
                for area in [f.area, f.second] {
                    let revision = await service.store.snapshot().contextRevision ?? 0
                    let join: CJ = .object(["action": .string("join"), "installation": .id(installation),
                        "workspaceID": .id(workspace), "generation": .id(try #require(package.generation)),
                        "revision": .int(revision), "area": .id(area.id)])
                    _ = try await gateway.manage(join, device: f.remote.id, service: service)
                }
                let account = try await seedGrant(f, installation: installation, transport: transport)
                let page = try await bind(f, account: account, area: f.area)
                let other = try await bind(f, account: account, area: f.second)
                try verifyScope(account, page: page, state: await service.store.snapshot())
                let expected: CJ = .object(["title": .string("Visible")])
                #expect(try await f.call(page, "items")["data"] == expected)

                func count() throws -> Int { try Data(contentsOf: root.appending(path: "calls")).count }
                for key in ["path", "query", "method", "headers", "resource", "origin"] {
                    let payload: CJ = .object(["action": .string("invoke"), "binding": .id(page.id),
                        "version": .int(page.version), "area": .id(page.area), "operation": .string("items"),
                        "hostCapabilities": HostCapability.advertisement, "requestID": .id(UUID()),
                        "readOnly": .bool(true), "input": .object([key: .string("changed")])])
                    await #expect(throws: (any Error).self) {
                        try await service.invokePage(payload, device: f.remote.id)
                    }
                }
                let second = try await service.store.snapshot().pageConnector(other)
                _ = try await f.manage("remove", ["binding": .id(second.id)], as: f.owner.id)
                await #expect(throws: (any Error).self) { try await f.call(other, "items") }
                #expect(try count() == 1)
                let renamed = try signer.document(2, fields: ["name": .string("Updated")])
                try await service.store.acceptOAuthSnapshot(renamed, keys: keys, workspace: workspace)
                #expect(try await f.call(page, "items")["data"] == expected)

                let pause = root.appending(path: "pause")
                try Data().write(to: pause)
                let pending = Task { try await f.call(page, "items") }
                defer { pending.cancel() }
                for _ in 0..<200 {
                    if try count() == 3 { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(count() == 3)
                let current = try #require(await service.store.snapshot().oauthIdentity("demo"))
                let read = current.profile.read
                let changed: CJ = .object(["operation": .string(read.operation), "method": .string("GET"),
                    "path": .string("/v1/changed"), "fields": .array(read.fields.map(CJ.string)),
                    "scope": .string(read.scope), "callers": .array([.string("view")])])
                let revision = try signer.document(3, fields: ["read": changed])
                try await service.store.acceptOAuthSnapshot(revision, keys: keys, workspace: workspace)
                try FileManager.default.removeItem(at: pause)
                await #expect(throws: (any Error).self) { try await pending.value }
                await #expect(throws: (any Error).self) { try await f.call(page, "items") }
                try await service.store.acceptOAuthSnapshot(signer.document(4), keys: keys, workspace: workspace)
                await #expect(throws: (any Error).self) { try await f.call(page, "items") }
                #expect(try count() == 3)
            }
        }
    }

    /// Only the browser result is simulated. Use the live signed installation,
    /// current authorization pin, host vault and paired View operation.
    private func seedGrant(_ f: AccountFixture, installation: UUID,
                           transport: ServiceTransport) async throws -> HostAccount {
        let state = await f.service.store.snapshot()
        let provider = try #require(OAuthProvider.standardProfile(installation: installation, entry: "demo", in: state))
        var fields: [String: CJ] = [
            "installation": .id(installation), "entry": .string("demo"), "declaration": .string("demo"),
            "origin": .string("https://api.example.com"), "method": .string("oauth"), "name": .string("Test"),
            "subject": .string("oauth"), "scopes": .array([.string("read")]),
            "hostCapabilities": HostCapability.advertisement
        ]
        let pending = try HostAccount(registration: .object(fields), id: UUID(), generation: UUID(),
                                      owner: f.owner.id, state: state, oauth: true)
        let callback = try await OAuthCallback(provider: provider, expiry: .now + .seconds(10))
        defer { callback.close() }
        let pin = try await provider.begin(pending, callback: callback, transport: transport).1
        let secret = try await provider.exchange(.code("synthetic", callback), account: pending,
                                                 registration: pin, transport: transport)
        fields["subject"] = .string(try #require(secret.oauth?.verifiedSubject))
        let account = try HostAccount(registration: .object(fields), id: pending.id, generation: pending.generation,
                                      owner: f.owner.id, state: state, oauth: true)
        try #require(provider.accepts(secret, for: account))
        try f.vault.stage(secret, for: account)
        try await f.service.store.update { state in state.components.connections[account.id] = try .encoding(account) }
        return account
    }

    private func verifyScope(_ account: HostAccount, page: ComponentBinding, state: ServerState) throws {
        let binding = try state.pageConnector(page)
        let operation = try #require(state.installed?[binding.component]?.definition(binding)?["operations"]?.list.first)
        _ = try OAuthServiceRead.provider(for: account, binding: binding, operation: operation, in: state)
        let changes: [(String, CJ)] = [("installation", .id(UUID())), ("workspace", .id(UUID())),
            ("declaration", .string("other")), ("origin", .string("https://other.test")),
            ("endpoint", .string("https://other.test")), ("method", .string("token")),
            ("permissions", .array([.string("other")])), ("permissions", .array([.string("read"), .string("write")]))]
        for (field, value) in changes {
            var fields = try #require(CJ.encoding(account).objectValue)
            fields[field] = value
            let changed = try HostAccount.decode(.object(fields))
            #expect(throws: ComponentAdapterError.denied) {
                try OAuthServiceRead.provider(for: changed, binding: binding, operation: operation, in: state)
            }
        }
        var detached = state
        detached.installed?[binding.component]?.github = nil
        #expect(throws: ComponentAdapterError.denied) {
            try OAuthServiceRead.provider(for: account, binding: binding, operation: operation, in: detached)
        }
    }

    private func bind(_ f: AccountFixture, account: HostAccount, area: Area) async throws -> ComponentBinding {
        let common: [String: CJ] = ["installation": .id(account.installation), "area": .id(area.id)]
        let connector: [String: CJ] = ["kind": .string("connector"), "entry": .string(account.entry),
            "connection": .id(account.id), "resources": .array([.string(account.entry)]),
            "operations": .array([.string("items")])]
        _ = try await f.manage("bind", ["binding": .object(common.merging(connector) { $1 })], as: f.remote.id)
        let binding = try #require(await f.service.store.snapshot().bindings?.last)
        let view: [String: CJ] = ["kind": .string("view"), "entry": .string("panel"), "connector": .id(binding.id)]
        _ = try await f.manage("bind", ["binding": .object(common.merging(view) { $1 })], as: f.remote.id)
        return try #require(await f.service.store.snapshot().bindings?.last)
    }
}
#endif
