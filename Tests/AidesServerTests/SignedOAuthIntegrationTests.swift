#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// The ZIP and catalogs come from the independent template and registry tools.
/// Only the trust roots and routing change. No provider, account, installation,
/// binding, host proof, approval, OAuth state or service result is injected.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SIGNED_OAUTH_MIRROR"] != nil))
struct SignedOAuthIntegrationTests {
    private struct Workspace {
        let mirror: SignedOAuthMirror
        let service: AidesService
        let gateway: OperationGateway
        let device: UUID
        let area: UUID
        let id: UUID

        init(_ root: URL, mirror: SignedOAuthMirror) async throws {
            self.mirror = mirror
            let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path,
                                             "AIDES_MODEL_CACHE_DIR":root.appending(path:"cache").path])
            service = try await AidesService(host:host)
            gateway = OperationGateway(registry:ComponentRegistry(workspace:host.directory))
            device = try await service.pair(code:host.createInvite(), name:"Fixture Mac").deviceID
            id = try #require(await service.store.snapshot().workspaceID)
            var registration = DeviceCall(.register, workspace:id)
            registration.profile = .init(device, alias:"Fixture Mac", enabled:false)
            registration.localProof = try host.createDesktopProof(workspace:id, device:device)
            let board = try await service.deviceCall(registration,device:device).board
            try #require(board.host == device)
            let selected = Area(name:"Fixture",icon:.book,sortOrder:0)
            try await service.store.update { $0.app.areas.append(selected) }
            area = selected.id
        }

        @discardableResult
        func manage(_ action: String, _ fields: [String:CJ] = [:], snapshot: Int = 1,
                    on server: AidesService? = nil) async throws -> CJ {
            var payload = fields
            let current = server ?? service
            payload["action"] = .string(action)
            payload["workspaceID"] = .id(id)
            if !["oauthProfiles","oauthPoll","oauthCancel"].contains(action) {
                payload["revision"] = .int(await current.store.snapshot().contextRevision ?? 0)
                if action != "join" && action != "disconnect" {
                    payload["hostCapabilities"] = HostCapability.advertisement
                }
            }
            return try await gateway.manage(.object(payload), device:device, service:current,
                                            distribution:mirror.source(snapshot))
        }

        func install(snapshot: Int = 1) async throws -> UUID {
            let package = try await OAuthChannelTests.install(mirror.source(snapshot), service:service,device:device)
            let key = try #require(package.installation)
            let generation = try #require(package.generation)
            try #require(package.github?.official == true && package.manifest.id == "demo")
            try gateway.registry.verifyContents(package)
            try await manage("join", ["area":.id(area),"installation":.id(key),"generation":.id(generation)])
            return key
        }

        func select(_ installation: UUID, expected: String = "available") async throws -> CJ? {
            let result = try await manage("oauthProfiles", ["installation":.id(installation),"entry":.string("demo")])
            #expect(result["availability"] == .string(expected))
            return result["profiles"]?.list.first { $0["id"] == .string("demo") && $0["standard"] == .bool(true) }
        }

        func update(_ revision: Int, expecting result: String = "accepted") async throws {
            let check = try await manage("updates", ["fresh":.bool(true)],snapshot:revision)
            try #require(check["oauthRefresh"] == .string(result))
        }
    }

    @Test func packageAloneCannotConferTrust() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await Workspace(root, mirror:SignedOAuthMirror())
        let installation = try await f.install(snapshot:0)
        #expect(try await f.select(installation,expected:"offline") == nil)
        let manual: [String:CJ] = ["installation":.id(installation),"entry":.string("demo"),
            "name":.string("Manual"),"declaration":.string("demo"),"origin":.string("https://api.example.com"),
            "scopes":.array([.string("read")]),"subject":.string("oauth"),"method":.string("token"),
            "secret":.string("invalid-fixture")]
        await #expect(throws:(any Error).self) { try await f.manage("connect",manual) }
        try await f.update(1)
        #expect(try await f.select(installation)?["profileEpoch"] == .int(1))
        await #expect(throws:(any Error).self) { try await f.manage("connect",manual) }
        #expect(await f.service.store.snapshot().components.connections.isEmpty)
        try await f.update(0,expecting:"offline")
        #expect(try await f.select(installation)?["profileEpoch"] == .int(1))
    }

    private struct Peer {
        let root: URL
        let port: Int

        static var script: String {
            URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path:"Fixtures/Transport/standard_oauth.py").path
        }

        var trace: [String] {
            let log = try? String(contentsOf:root.appending(path:"calls"),encoding:.utf8)
            return (log ?? "").split(separator:"\n").map(String.init)
        }

        func browse(_ authorization: String) throws {
            let browser = Process(), input = Pipe()
            browser.executableURL = URL(filePath:"/usr/bin/python3")
            browser.arguments = ["-I",Self.script,"browse",String(port)]
            browser.currentDirectoryURL = root
            browser.standardInput = input
            browser.standardError = FileHandle.nullDevice
            try browser.run()
            try input.fileHandleForWriting.write(contentsOf:Data(authorization.utf8))
            try input.fileHandleForWriting.close()
            browser.waitUntilExit()
            try #require(browser.terminationStatus == 0)
        }
    }

    private struct Integration {
        let f: Workspace
        let peer: Peer
        let installation: UUID

        func begin(_ profile: CJ) async throws -> CJ {
            var fields: [String:CJ] = ["installation":.id(installation),"entry":.string("demo"),
                "name":.string("Fixture"),"method":.string("oauth"),"subject":.string("oauth")]
            for key in ["origin","declaration","scopes","profileEpoch","semanticDigest"] { fields[key] = profile[key] }
            return try await f.manage("oauthBegin",fields)
        }

        func login(_ profile: CJ) async throws -> HostAccount {
            let start = try await begin(profile)
            let flow = try CJ.id(start.identifier("flow"))
            try peer.browse(start.field("authorization"))
            let receipt = try await f.manage("oauthPoll", ["flow":flow])
            let id = try receipt.identifier("connection")
            let row = try #require(await f.service.store.snapshot().components.connections[id])
            let account = try HostAccount.decode(row)
            try #require(account.subject == "synthetic-reader" && account.scopes == ["read"])
            #expect(account.owner == f.device && account.installation == installation)
            #expect(receipt.objectValue?.keys.sorted() == ["connection"])
            let status = try await f.manage("accountStatus",["connection":.id(account.id)])
            #expect(status["status"] == .string("connected") && status["canRotate"] == .bool(false))
            return account
        }

        func bind(_ account: HostAccount) async throws -> ComponentBinding {
            try await f.manage("bind",["binding":.object(["kind":.string("connector"),"entry":.string("demo"),
                "installation":.id(installation),"area":.id(f.area),"connection":.id(account.id),
                "resources":.array([.string("demo")]),"operations":.array([.string("items")])])])
            let connector = try #require(await f.service.store.snapshot().bindings?.last)
            try await f.manage("bind",["binding":.object(["kind":.string("view"),"entry":.string("panel"),
                "installation":.id(installation),"area":.id(f.area),"connector":.id(connector.id)])])
            let panel = try #require(await f.service.store.snapshot().bindings?.last)
            let page = try await f.manage("page",["binding":.id(panel.id),"area":.id(f.area),
                "version":.int(panel.version),"presentationVersion":.int(4)])
            try #require(page["page"]?["actions"]?.list.first?["operation"] == .string("items"))
            return panel
        }

        func invoke(_ panel: ComponentBinding, input: CJ = .object([:]), automatic: Bool = false,
                    on server: AidesService? = nil) async throws -> CJ {
            try await f.manage("invoke",["binding":.id(panel.id),"area":.id(panel.area),"version":.int(panel.version),
                "requestID":.id(UUID()),"operation":.string("items"),"source":.string("items"),
                "presentationVersion":.int(4),"readOnly":.bool(automatic),"input":input],on:server)
        }

        func decide(_ ticket: CJ, panel: ComponentBinding, allow: Bool = true, on server: AidesService? = nil) async throws -> CJ {
            try await f.manage("approve",["binding":.id(panel.id),"area":.id(panel.area),"version":.int(panel.version),
                "presentationVersion":.int(4),"allow":.bool(allow),"approval":.id(try ticket.identifier("approval"))],on:server)
        }

        func read(_ panel: ComponentBinding, on server: AidesService? = nil) async throws -> CJ {
            let ticket = try await invoke(panel,on:server)
            let result = try await decide(ticket,panel:panel,on:server)
            guard result["status"] == .string("ok"), let data = result["data"] else { throw ComponentAdapterError.denied }
            return data
        }

        func blocked(_ panel: ComponentBinding, on server: AidesService? = nil) async throws {
            let before = peer.trace
            await #expect(throws:(any Error).self) { try await read(panel,on:server) }
            #expect(peer.trace == before)
        }
    }

    @Test func signedServiceLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let mirror = try SignedOAuthMirror()
        let server = Process(), output = Pipe()
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",Peer.script]
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        server.currentDirectoryURL = root
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:output.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let coordinator = OAuthCoordinator(transport:.init(loopbackTestAnchor:anchor,port:port))
        try await OAuthDelivery.$testKeys.withValue(mirror.keys) {
            try await OAuthCoordinator.$current.withValue(coordinator) {
                let f = try await Workspace(root,mirror:mirror)
                let peer = Peer(root:root,port:port)
                let initial = try await f.manage("oauthProfiles")
                #expect(initial["profiles"]?.list.contains { $0["id"] == .string("demo") } == false)
                let installation = try await f.install()
                let x = Integration(f:f,peer:peer,installation:installation)
                let profile = try #require(try await f.select(installation))
                #expect(profile["profileEpoch"] == .int(1))
                #expect(profile["scopes"] == .array([.string("read")]))
                try await exerciseRenewal(x,profile:profile)
                try await exerciseRevisions(x,profile:profile)
                print("Signed OAuth service fixture events:",peer.trace.joined(separator:" "))
            }
        }
    }

    private func exerciseRenewal(_ x: Integration, profile: CJ) async throws {
        let f = x.f, peer = x.peer
        let marker = peer.root.appending(path:"short")
        try Data().write(to:marker)
        let account = try await x.login(profile)
        try FileManager.default.removeItem(at:marker)
        let panel = try await x.bind(account)
        let denied = try await x.invoke(panel)
        #expect(denied["status"] == .string("waiting"))
        #expect(try await x.decide(denied,panel:panel,allow:false)["status"] == .string("denied"))
        await #expect(throws:(any Error).self) { try await x.invoke(panel,automatic:true) }
        await #expect(throws:(any Error).self) { try await x.invoke(panel,input:.object(["path":.string("/v1/me")])) }
        #expect(peer.trace == ["authorize","exchange","identity"])
        let full = CJ.object(["title":.string("Full item")])
        #expect(try await x.read(panel) == full)
        try #require(peer.trace == ["authorize","exchange","identity","read"])
        // Cross the 60-second refresh threshold using the issuer's actual expiry.
        let vault = HostAccountVault(host:f.service.host)
        let old = try vault.read(account)
        let deadline = old.expiresAt
        let expires = try #require(deadline)
        let seconds = max(0, expires - Int(Date().timeIntervalSince1970) - 59)
        try #require(seconds <= 10)
        try await Task.sleep(for:.seconds(seconds))
        async let first = x.read(panel)
        async let second = x.read(panel)
        let reads = try await [first,second]
        #expect(reads == [full,full])
        let fresh = try vault.read(account)
        let rotated = fresh.version != old.version && fresh.access != old.access && fresh.refresh != old.refresh
        #expect(rotated)
        #expect(peer.trace == ["authorize","exchange","identity","read","refresh","identity","read","read"])
        let snapshot = try JSONEncoder().encode(await f.service.store.snapshot())
        for token in [old.access,old.refresh,fresh.access,fresh.refresh].compactMap({ $0 }) {
            let leaked = snapshot.range(of:Data(token.utf8)) != nil
            #expect(!leaked)
        }
        let disconnect = try await f.manage("disconnect",["connection":.id(account.id)])
        #expect(disconnect["local"] == .string("disconnected") && disconnect["provider"] == .string("accepted"))
        #expect(peer.trace.last == "revoke")
        #expect(throws:(any Error).self) { _ = try vault.read(account) }
        try await x.blocked(panel)
    }

    private func exerciseRevisions(_ x: Integration, profile: CJ) async throws {
        let f = x.f, peer = x.peer
        let full = CJ.object(["title":.string("Full item")])
        let original = try await x.login(profile)
        let panel = try await x.bind(original)
        try await f.update(2)
        let renamed = try #require(try await f.select(x.installation))
        #expect(renamed["name"] != profile["name"] && renamed["semanticDigest"] == profile["semanticDigest"])
        #expect(renamed["profileEpoch"] == profile["profileEpoch"])
        #expect(try await x.read(panel) == full)
        let ticket = try await x.invoke(panel)
        let pending = try await x.begin(renamed)
        try peer.browse(pending.field("authorization"))
        let before = peer.trace
        try await f.update(3)
        let reduced = try #require(try await f.select(x.installation))
        #expect(reduced["semanticDigest"] != renamed["semanticDigest"] && reduced["profileEpoch"] == .int(3))
        let stale = try await f.manage("accountStatus",["connection":.id(original.id)])
        #expect(stale["status"] == .string("unavailable") && stale["canRotate"] == .bool(false))
        let flow = try CJ.id(pending.identifier("flow"))
        await #expect(throws:(any Error).self) { try await f.manage("oauthPoll",["flow":flow]) }
        await #expect(throws:(any Error).self) { _ = try await x.begin(renamed) }
        await #expect(throws:(any Error).self) { try await x.decide(ticket,panel:panel) }
        try await x.blocked(panel)
        #expect(peer.trace == before)
        let marker = peer.root.appending(path:"expire")
        try Data().write(to:marker)
        let narrow = try await x.login(reduced)
        try FileManager.default.removeItem(at:marker)
        let limited = try await x.bind(narrow)
        let prior = try HostAccountVault(host:f.service.host).read(narrow)
        let deadline = prior.expiresAt
        let expires = try #require(deadline)
        let delay = max(0, expires - Int(Date().timeIntervalSince1970) + 1)
        try #require(delay <= 6)
        try await Task.sleep(for:.seconds(delay))
        let expired = prior.expired
        try #require(expired)
        #expect(try await x.read(limited) == .object(["title":.string("Summary")]))
        #expect(peer.trace.suffix(3) == ["refresh","identity","read"])
        try await f.update(4)
        #expect(try await f.select(x.installation,expected:"withdrawn") == nil)
        try await f.update(1,expecting:"rejected")
        #expect(try await f.select(x.installation,expected:"withdrawn") == nil)
        try await x.blocked(limited)
        try await f.update(5)
        let restored = try #require(try await f.select(x.installation))
        #expect(restored["semanticDigest"] == profile["semanticDigest"] && restored["profileEpoch"] == .int(5))
        await #expect(throws:(any Error).self) { _ = try await x.begin(profile) }
        try await x.blocked(panel)
        try await x.blocked(limited)
        let account = try await x.login(restored)
        let current = try await x.bind(account)
        let reopened = try await AidesService(host:f.service.host)
        #expect(try await x.read(current,on:reopened) == full)
        try await x.blocked(panel,on:reopened)
        try await x.blocked(limited,on:reopened)
        let staleBefore = peer.trace
        for prior in [original,narrow] {
            let staleReceipt = try await f.manage("disconnect",["connection":.id(prior.id)],on:reopened)
            #expect(staleReceipt["local"] == .string("disconnected") && staleReceipt["provider"] == .string("unconfirmed"))
        }
        #expect(peer.trace == staleBefore)
        let receipt = try await f.manage("disconnect",["connection":.id(account.id)],on:reopened)
        #expect(receipt["provider"] == .string("accepted"))
        try await x.blocked(current,on:reopened)
        #expect(!peer.trace.contains("rejected"))
        #expect(await reopened.store.snapshot().components.connections.isEmpty)
    }
}
#endif
